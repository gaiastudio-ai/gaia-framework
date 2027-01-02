#!/usr/bin/env bats
# listed-bats-file-executed.bats — a listed bats file of which no test ran
# cannot back a PASSED in the three test gates.
#
# Every test goes through the real scripts from producer to the gate row.
# Made-up story keys are built at run time.

load 'test_helper'

bats_require_minimum_version 1.5.0

PLUGIN="$BATS_TEST_DIRNAME/.."
SCRIPTS="$PLUGIN/scripts"
RUNNER="$SCRIPTS/review-common/qa-test-runner.sh"
GATE="$SCRIPTS/review-gate.sh"
CHECK_MERGED="$PLUGIN/skills/gaia-test-automate/scripts/subcmd-check-merged.sh"
PHASE2="$PLUGIN/skills/gaia-test-automate/scripts/phase2-execute.sh"
RECORDER="$PLUGIN/skills/gaia-qa-tests/scripts/record-ac-evidence.sh"

setup() {
  common_setup
  [ -f "$RUNNER" ]       || { echo "runner not found: $RUNNER" >&2; return 1; }
  [ -f "$GATE" ]         || { echo "gate not found: $GATE" >&2; return 1; }
  [ -f "$CHECK_MERGED" ] || { echo "check-merged not found: $CHECK_MERGED" >&2; return 1; }
  [ -f "$PHASE2" ]       || { echo "phase2 not found: $PHASE2" >&2; return 1; }
  [ -f "$RECORDER" ]     || { echo "recorder not found: $RECORDER" >&2; return 1; }
  KEY="E$((RANDOM % 900 + 100))-S$((RANDOM % 900 + 100))"
  TEST_TMP="$(cd "$TEST_TMP" && pwd -P)"
  unset PROJECT_PATH GAIA_PARALLEL_EXECUTION GAIA_SHARED_CONFIG \
    IMPLEMENTATION_ARTIFACTS GAIA_STATE_DIR _GAIA_PATHS_LOADED \
    GAIA_CONFIG_DIR GAIA_ARTIFACTS_DIR GAIA_MEMORY_DIR \
    GAIA_CUSTOM_DIR GAIA_KNOWLEDGE_DIR GAIA_CHECKPOINT_DIR \
    MEMORY_PATH CHECKPOINT_PATH REVIEW_GATE_PROOF_OF_EXECUTION 2>/dev/null || true
}

teardown() { common_teardown; }

# --- helpers ---------------------------------------------------------------

_make_project() {
  ROOT="$TEST_TMP/proj"
  mkdir -p "$ROOT/.gaia"/{config,state,memory,artifacts/planning-artifacts,artifacts/implementation-artifacts}
  printf '# Epics\n' > "$ROOT/.gaia/artifacts/planning-artifacts/epics-and-stories.md"
  export PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT"
  TREE="$TEST_TMP/tree"
  mkdir -p "$TREE/tests"
  git -C "$TREE" init -q 2>/dev/null
  git -C "$TREE" config user.email fixture@example.invalid
  git -C "$TREE" config user.name fixture
  git -C "$TREE" config commit.gpgsign false
}

_bats_file() {
  local dir="$1" name="$2" body="$3"
  local kw="@test"
  { printf '#!/usr/bin/env bats\n'
    printf '%s "%s" {\n%s\n}\n' "$kw" "$name" "$body"; } > "$dir/$name.bats"
}

_multi_bats_file() {
  local dir="$1" filename="$2"
  shift 2
  local kw="@test"
  printf '#!/usr/bin/env bats\n' > "$dir/$filename.bats"
  while [ "$#" -ge 2 ]; do
    printf '%s "%s" {\n%s\n}\n' "$kw" "$1" "$2" >> "$dir/$filename.bats"
    shift 2
  done
}

_commit() {
  git -C "$TREE" add -A
  git -C "$TREE" -c commit.gpgsign=false commit -q --allow-empty -m "${1:-fixture}" 2>/dev/null
  HEAD_SHA="$(git -C "$TREE" rev-parse HEAD)"
}

_story() {
  local D="$ROOT/.gaia/artifacts/implementation-artifacts/epic-fixture/$KEY-demo"
  STORY_DIR="$D"
  mkdir -p "$D/reviews"
  printf '# report\n' > "$D/reviews/report.md"
  STORY="$D/story.md"
  REPORT="$D/reviews/report.md"
  { printf -- '---\ntemplate: '\''story'\''\nkey: "%s"\nstatus: review\n---\n\n# Story\n\n## Acceptance Criteria\n\n- [x] **AC1:** Given a, when b, then c.\n- [x] **AC2:** Given d, when e, then f.\n\n### File List\n\n' "$KEY"
    for f in "$@"; do printf -- '- `%s`\n' "$f"; done
    printf '\n## Review Gate\n\n| Review | Status | Report | Reviewed SHA |\n|---|---|---|---|\n'
    for g in "Code Review" "QA Tests" "Security Review" "Test Automation" "Test Review" "Performance Review"; do
      printf '| %s | UNVERIFIED | --- | absent |\n' "$g"
    done
  } > "$STORY"
}

_config() {
  CONFIG="$TEST_TMP/project-config.yaml"
  cat > "$CONFIG" <<CFG
project_root: $ROOT
project_path: $TREE
test_execution:
  tier_1:
    placement: local
    command: "bats tests/"
    timeout_seconds: 120
CFG
}

_config_timeout() {
  CONFIG="$TEST_TMP/project-config.yaml"
  cat > "$CONFIG" <<CFG
project_root: $ROOT
project_path: $TREE
test_execution:
  tier_1:
    placement: local
    command: "bats tests/"
    timeout_seconds: $1
CFG
}

_run_qa() {
  WORKDIR="$TEST_TMP/run"
  mkdir -p "$WORKDIR"
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --story-key "$KEY" --workdir "$WORKDIR" --config "$CONFIG" \
    --context local --story-file "$STORY" --require-story-scope \
    --code-tree "$TREE"
}

_run_qa_no_scope() {
  WORKDIR="$TEST_TMP/run"
  mkdir -p "$WORKDIR"
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --story-key "$KEY" --workdir "$WORKDIR" --config "$CONFIG" \
    --context local --story-file "$STORY" \
    --code-tree "$TREE"
}

_qa_evidence() { printf '%s/execution-evidence.json' "$WORKDIR"; }

_gate_update() {
  local gate="$1" ev="$2"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "$gate" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$ev"
}

_row_status() {
  awk -F'|' -v g="$1" '{gsub(/^ +| +$/,"",$2); if ($2 == g) {gsub(/^ +| +$/,"",$3); print $3}}' "$STORY"
}

_assert_unchanged() { [ "$(_row_status "$1")" = "UNVERIFIED" ]; }

_snapshot_story() { cp "$STORY" "$TEST_TMP/story-before.md"; }

_assert_story_unchanged() { cmp "$STORY" "$TEST_TMP/story-before.md"; }

_force_gate_passed() {
  local gate="$1" sha="$2" tmpf="$STORY.forcetmp.$$"
  awk -v g="$gate" -v s="$sha" '{
    if (index($0, g)) { sub(/UNVERIFIED|FAILED/, "PASSED"); sub(/absent/, s) }
    print
  }' "$STORY" > "$tmpf" && mv "$tmpf" "$STORY"
}

# --- bash-3.2-safe assertion helpers (no [[ ]]) ---------------------------
# Each helper prints the actual value and returns 1 on mismatch, so the test
# fails with a readable diff even on bash 3.2 where a bare [[ ]] that is not
# the last command silently passes.

_err_has() {
  case "$stderr" in *"$1"*) return 0 ;; esac
  printf 'expected stderr to contain: %s\nactual: %s\n' "$1" "$stderr" >&2
  return 1
}

_out_has() {
  case "$output" in *"$1"*) return 0 ;; esac
  printf 'expected output to contain: %s\nactual: %s\n' "$1" "$output" >&2
  return 1
}

_out_lacks() {
  case "$output" in *"$1"*)
    printf 'expected output NOT to contain: %s\nactual: %s\n' "$1" "$output" >&2
    return 1 ;; esac
}

_either_has() {
  case "$output" in *"$1"*) return 0 ;; esac
  case "$stderr" in *"$1"*) return 0 ;; esac
  printf 'expected output or stderr to contain: %s\n' "$1" >&2
  return 1
}

_err_lacks() {
  case "$stderr" in *"$1"*)
    printf 'expected stderr NOT to contain: %s\nactual: %s\n' "$1" "$stderr" >&2
    return 1 ;; esac
}

_line_has() {
  case "${lines[$1]}" in *"$2"*) return 0 ;; esac
  printf 'expected line %d to contain: %s\nactual: %s\n' "$1" "$2" "${lines[$1]}" >&2
  return 1
}

_out_nomatch() {
  if grep -q "$1" <<<"$output"; then
    printf 'expected output NOT to match: %s\nactual: %s\n' "$1" "$output" >&2
    return 1
  fi
}

# Assert that the recorder did NOT create ac-evidence.json.
# `! [ -f ... ]` in the middle of a bats test does not fail under set -e,
# so this helper exists to make the assertion reliable.
_nothing_recorded() {
  if [ -f "$STORY_DIR/ac-evidence.json" ]; then
    printf 'expected ac-evidence.json not to exist, but it does\n' >&2
    return 1
  fi
}

_nojq_shim() {
  local dir="${BATS_FILE_TMPDIR}/nojq-shim"
  if [ -d "$dir" ] && [ -x "$dir/awk" ]; then printf '%s' "$dir"; return; fi
  mkdir -p "$dir"
  local prog real
  for prog in awk bash basename cat chmod cp cut date diff dirname \
    env false find git grep head id ln ls mkdir mktemp mv perl \
    printf rm sed sh shasum sha256sum sort stat tail tee touch \
    tr true uname wc xargs; do
    real="$(command -v "$prog" 2>/dev/null)" || continue
    [ -x "$real" ] || continue
    ln -sf "$real" "$dir/$prog" 2>/dev/null || true
  done
  printf '%s' "$dir"
}

# --- macOS CI stub helpers -------------------------------------------------

_stub_key() { printf '%s' "$1" | tr '/?&=' '____'; }

# The stub logs every call to GH_STUB_CALL_LOG. Log modes:
#   escape — first call without --allow-escape-sequences fails with the real
#            gh message; second call with the flag succeeds.
#   direct — first call without the flag succeeds; a call WITH the flag
#            exits non-zero (old gh that does not know the flag).
#   expired — every call to the logs endpoint fails with HTTP 410.
_install_mac_gh_stub() {
  local stub_dir="$TEST_TMP/gh-stubs"
  local stub_bin="$TEST_TMP/gh-bin"
  mkdir -p "$stub_dir" "$stub_bin"
  GH_STUB_CALL_LOG="$TEST_TMP/gh-calls.log"
  : > "$GH_STUB_CALL_LOG"
  export GH_STUB_CALL_LOG
  cat > "$stub_bin/gh" <<'GH_STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_STUB_CALL_LOG:-/dev/null}"
if [ "$1" = "repo" ]; then printf '%s\n' "${GH_STUB_REPO:-acme/widgets}"; exit 0; fi
[ "$1" = "api" ] || exit 64
path="$2"; shift 2
has_esc=0
for a in "$@"; do [ "$a" = "--allow-escape-sequences" ] && has_esc=1; done
key="$(printf '%s' "$path" | tr '/?&=' '____')"
case "$path" in
  */jobs/*/logs)
    case "${GH_STUB_LOG_MODE:-direct}" in
      escape)
        if [ "$has_esc" -eq 1 ]; then cat "$GH_STUB_DIR/logs"; exit 0; fi
        printf 'the response contains terminal escape sequences; pass --allow-escape-sequences to output it anyway\n' >&2
        exit 1 ;;
      expired)
        printf 'HTTP 410: log has expired and is no longer available\n' >&2
        exit 1 ;;
      direct)
        if [ "$has_esc" -eq 1 ]; then
          printf 'unknown flag: --allow-escape-sequences\n' >&2
          exit 1
        fi
        cat "$GH_STUB_DIR/logs"; exit 0 ;;
    esac ;;
  *)
    [ -f "$GH_STUB_DIR/$key" ] || { printf 'gh: Not Found (HTTP 404)\n' >&2; exit 1; }
    cat "$GH_STUB_DIR/$key" ;;
esac
GH_STUB
  chmod +x "$stub_bin/gh"
  export GH_STUB_DIR="$stub_dir" GH_STUB_REPO="acme/widgets"
  export GH_STUB_LOG_MODE="direct"
  export PATH="$stub_bin:$PATH"
  MAC_RUN_ID=5000
  MAC_PR_NO=50
  MAC_JOB_ID=12345
}

_mac_stub_run() {
  local conclusion="$1" head="$2" attempt="${3:-1}"
  jq -n --argjson id "$MAC_RUN_ID" --argjson a "$attempt" \
    --arg c "$conclusion" --arg s "completed" --arg h "$head" \
    '{id:$id, run_attempt:$a, status:$s, conclusion:$c, head_sha:$h}' \
    > "$GH_STUB_DIR/$(_stub_key "repos/$GH_STUB_REPO/actions/runs/$MAC_RUN_ID/attempts/$attempt")"
}

_mac_stub_jobs() {
  local spec list='[]'
  for spec in "$@"; do
    local name="${spec%%:*}" rest="${spec#*:}"
    local conclusion="${rest%%:*}" rest2="${rest#*:}"
    local job_id="${rest2%%:*}" labels="${rest2#*:}"
    list="$(printf '%s' "$list" | jq -c --arg n "$name" --arg c "$conclusion" \
      --argjson id "$job_id" --arg l "$labels" \
      '. + [{name:$n, conclusion:$c, id:$id, labels:($l | split(","))}]')"
  done
  printf '%s' "$list" | jq '{total_count:length, jobs:.}' \
    > "$GH_STUB_DIR/$(_stub_key "repos/$GH_STUB_REPO/actions/runs/$MAC_RUN_ID/attempts/1/jobs?per_page=100&page=1")"
}

_mac_stub_pr() {
  jq -n --argjson n "$MAC_PR_NO" --argjson m "$1" --arg h "$2" --arg mc "$3" \
    '{number:$n, merged:$m, head:{sha:$h}, merge_commit_sha:$mc}' \
    > "$GH_STUB_DIR/$(_stub_key "repos/$GH_STUB_REPO/pulls/$MAC_PR_NO")"
}

_make_job_log() {
  local file="$1" os_name="$2"
  shift 2
  local ts="2026-12-27T20:54:03.0000000Z"
  {
    printf '\xEF\xBB\xBF'
    printf '%s \033[36;1m##[group]Operating System\033[0m\n' "$ts"
    printf '%s %s\n' "$ts" "$os_name"
    printf '%s 26.7.3\n' "$ts"
    printf '%s ##[endgroup]\n' "$ts"
    while [ "$#" -ge 2 ]; do
      local label="$1" tap="$2"
      shift 2
      printf '%s ##[group]%s\n' "$ts" "$label"
      while IFS= read -r _jl_line || [ -n "$_jl_line" ]; do
        printf '%s %s\n' "$ts" "$_jl_line"
      done <<< "$tap"
      printf '%s ##[endgroup]\n' "$ts"
    done
  } > "$file"
}

_mac_pr_head() { printf '%040d' 1; }

_mac_setup_success() {
  local label="$1" tap="$2" pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" "$label" "$tap"
}

_mac_setup_no_pr() {
  local label="$1" tap="$2" head_sha="$3"
  _mac_stub_run "success" "$head_sha"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" "$label" "$tap"
}

# _gh_log_calls PATTERN: count calls to the logs endpoint matching PATTERN.
_gh_log_calls() {
  grep -c "jobs/$MAC_JOB_ID/logs" "$GH_STUB_CALL_LOG" 2>/dev/null || printf '0'
}

# --- phase2 helper ---------------------------------------------------------

_phase2_run() {
  local tests_json="["
  local first=1 f
  for f in "$@"; do
    [ "$first" -eq 1 ] && first=0 || tests_json="$tests_json,"
    tests_json="$tests_json$(jq -nc --arg p "$TREE/$f" '{test_file: $p}')"
  done
  tests_json="$tests_json]"
  local plan_id="plan-$KEY" plan="$STORY_DIR/plan.md"
  local ledger="$ROOT/.gaia/state/.review-gate-ledger"
  mkdir -p "$ROOT/.gaia/state"
  cat > "$plan" <<PLAN
---
plan_id: "$plan_id"
approval:
  verdict: "PASSED"
  verdict_plan_id: "$plan_id"
analyzed_sources: []
proposed_tests: $tests_json
phase: approved
---
PLAN
  printf '%s\ttest-automate-plan\t%s\tPASSED\n' "$KEY" "$plan_id" >> "$ledger"
  local tenv="$STORY_DIR/test-env.yaml"
  printf 'tier_directories:\n  - "%s/tests"\n' "$TREE" > "$tenv"
  mkdir -p "$ROOT/.gaia/artifacts/test-artifacts/test-results"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    STORY_FILE="$STORY" \
    bash "$PHASE2" --story "$KEY" --plan "$plan" --ledger "$ledger" \
    --test-env "$tenv" --project-root "$ROOT" --report "$REPORT" \
    --commit "$HEAD_SHA" --repo "$TREE"
}

# ===================================================================
# QA Tests: producer to gate
# ===================================================================

@test "QA: passing file and all-skipped file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "skipped.bats"
  _err_has "all its tests were skipped"
}

@test "QA: passing file and empty file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf '#!/usr/bin/env bats\n# no test\n' > "$TREE/tests/empty.bats"
  _commit base
  _story tests/good.bats tests/empty.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "empty.bats"
  _err_has "holds no test"
}

@test "QA: only all-skipped file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "skipped.bats"
  _err_has "all its tests were skipped"
}

# ===================================================================
# check-merged: Test Automation and Test Review
# ===================================================================

@test "check-merged: passing and all-skipped, Test Automation refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  local ev="$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ -f "$ev" ]
  _snapshot_story
  _gate_update "Test Automation" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "Test Automation"
  _assert_story_unchanged
  _err_has "skipped.bats"
  _err_has "all its tests were skipped"
}

@test "check-merged: passing and all-skipped, Test Review refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  local ev="$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ -f "$ev" ]
  _gate_update "Test Automation" "$ev" || true
  _force_gate_passed "Test Automation" "$HEAD_SHA"
  _snapshot_story
  _gate_update "Test Review" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "Test Review"
  _assert_story_unchanged
  _err_has "skipped.bats"
  _err_has "all its tests were skipped"
}

@test "check-merged: passing and empty, both TA and TR refuse" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf '#!/usr/bin/env bats\n# no test\n' > "$TREE/tests/empty.bats"
  _commit base
  _story tests/good.bats tests/empty.bats
  _config
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  local ev="$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ -f "$ev" ]
  _snapshot_story
  _gate_update "Test Automation" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "Test Automation"
  _err_has "holds no test"
  _force_gate_passed "Test Automation" "$HEAD_SHA"
  local snap2="$TEST_TMP/story-before-tr.md"
  cp "$STORY" "$snap2"
  _gate_update "Test Review" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "Test Review"
  _err_has "holds no test"
  cmp "$STORY" "$snap2"
}

# ===================================================================
# check-merged evidence shape and report
# ===================================================================

@test "check-merged evidence has per-file fields, code_tree and report" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  local ev="$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ -f "$ev" ]
  # Evidence must have code_tree.
  jq -e 'has("code_tree")' "$ev" >/dev/null
  # Evidence must have per-file data.
  jq -e '.suites[0] | has("files")' "$ev" >/dev/null
  jq -e '.suites[0].files[] | select(.file | endswith("good.bats")) | .pass_count == 1 and .fail_count == 0 and .skip_count == 0' "$ev" >/dev/null
  jq -e '.suites[0].files[] | select(.file | endswith("skipped.bats")) | .pass_count == 0 and .skip_count == 1' "$ev" >/dev/null
  jq -e '.suites[0].files[] | select(.file | endswith("skipped.bats")) | .skipped_tests | length == 1' "$ev" >/dev/null
  # check-merged's report should have per-file lines.
  local report_file
  report_file="$(find "$out_dir" -name '*report*' -type f 2>/dev/null | head -1)"
  [ -n "$report_file" ]
  # Assert the full per-file report lines (path, executed count, skipped count).
  grep -qF -- "- tests/good.bats: 1 executed, 0 skipped" "$report_file"
  grep -qF -- "- tests/skipped.bats: 0 executed, 1 skipped" "$report_file"
}

# ===================================================================
# plan execution step (phase2-execute.sh)
# ===================================================================

@test "phase2: passing file and all-skipped file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _phase2_run tests/good.bats tests/skipped.bats
  [ "$(_row_status "Test Automation")" != "PASSED" ]
  _either_has "skipped.bats"
  _either_has "all its tests were skipped"
}

@test "phase2: passing file and empty file, gate refuses (control)" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf '#!/usr/bin/env bats\n# no test\n' > "$TREE/tests/empty.bats"
  _commit base
  _story tests/good.bats tests/empty.bats
  _phase2_run tests/good.bats tests/empty.bats
  [ "$(_row_status "Test Automation")" = "UNVERIFIED" ]
  _either_has "empty.bats"
}

@test "phase2: only all-skipped file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _phase2_run tests/skipped.bats
  [ "$(_row_status "Test Automation")" != "PASSED" ]
  _either_has "skipped.bats"
  _either_has "all its tests were skipped"
}

@test "phase2: all listed ran and Go file also listed, PASSED" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf 'package a\n' > "$TREE/tests/a_test.go"
  _commit base
  _story tests/good.bats tests/a_test.go
  _phase2_run tests/good.bats
  [ "$(_row_status "Test Automation")" = "PASSED" ]
}

# ===================================================================
# phase2 evidence fields
# ===================================================================

@test "phase2 evidence has skipped_tests and code_tree" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _phase2_run tests/good.bats tests/skipped.bats
  local ev="$ROOT/.gaia/artifacts/test-artifacts/test-results/$KEY-execution.json"
  [ -f "$ev" ]
  jq -e 'has("code_tree")' "$ev" >/dev/null
  # skipped.bats entry must have skipped_tests.
  jq -e '.suites[] | select((.file // "") | endswith("skipped.bats")) | .skipped_tests | length > 0' "$ev" >/dev/null
}

# ===================================================================
# evidence shape checks at the gate
# ===================================================================

@test "evidence without per-file entries, listed bats file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  local ev="$TEST_TMP/evidence.json"
  printf '{"suites":[{"name":"tier_1","command":"bats tests/","exit_code":0,"duration_seconds":1,"pass_count":1,"fail_count":0,"required":true}],"tier":"tier_1","context":"local","wall_clock_seconds":1,"head_sha":"%s"}\n' "$HEAD_SHA" > "$ev"
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "good.bats"
  _err_has "no per-file result"
  _err_has "capture the evidence again"
}

@test "evidence without code_tree, listed bats file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  local ev="$TEST_TMP/evidence.json"
  jq -n --arg h "$HEAD_SHA" --arg f "$TREE/tests/good.bats" \
    '{suites:[{name:"tier_1",command:"bats tests/good.bats",exit_code:0,duration_seconds:1,pass_count:1,fail_count:0,required:true,files:[{file:$f,exit_code:0,pass_count:1,fail_count:0,skip_count:0,timeout:false}]}],tier:"tier_1",context:"local",wall_clock_seconds:1,head_sha:$h}' > "$ev"
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "good.bats"
  _err_has "code_tree"
  _err_has "capture the evidence again"
}

# ===================================================================
# jq absent
# ===================================================================

@test "QA: jq absent with listed bats file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _snapshot_story
  local shim
  shim="$(_nojq_shim)"
  if PATH="$shim" command -v jq >/dev/null 2>&1; then
    printf 'jq should not be in shim PATH\n' >&2
    return 1
  fi
  run --separate-stderr env PATH="$shim" PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "jq"
}

@test "QA: jq absent, no bats listed, gate accepts (control)" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story src/main.go README.md
  _config
  local ev="$TEST_TMP/evidence.json"
  printf '{"suites":[{"name":"tier_1","command":"bats tests/","exit_code":0,"duration_seconds":1,"pass_count":1,"fail_count":0,"required":true}],"tier":"tier_1","context":"local","wall_clock_seconds":1,"head_sha":"%s"}\n' "$HEAD_SHA" > "$ev"
  local shim
  shim="$(_nojq_shim)"
  run --separate-stderr env PATH="$shim" PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# per-file evidence shape
# ===================================================================

@test "per-file evidence has nested files array with skip data" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "needs network"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  jq -e '.suites[0] | has("files")' "$ev" >/dev/null
  jq -e '.suites[0].files | length == 2' "$ev" >/dev/null
  # Full object compare of the skipped file.
  local actual
  actual="$(jq -c '.suites[0].files[] | select(.file | endswith("skipped.bats")) | {pass_count, fail_count, skip_count, skipped_tests}' "$ev")"
  local expected='{"pass_count":0,"fail_count":0,"skip_count":1,"skipped_tests":[{"name":"skipped","reason":"needs network"}]}'
  [ "$actual" = "$expected" ]
  # The passing file has the right counts.
  jq -e '.suites[0].files[] | select(.file | endswith("good.bats")) | .pass_count == 1 and .fail_count == 0 and .skip_count == 0' "$ev" >/dev/null
}

@test "skipped tests not counted as passed in QA evidence" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  local pass_count
  pass_count="$(jq -r '.suites[0].pass_count' "$ev")"
  [ "$pass_count" -eq 1 ]
}

@test "test name containing literal hash-skip counted as skipped" {
  _make_project
  local kw="@test"
  { printf '#!/usr/bin/env bats\n'
    printf '%s "has # skip in name" {\n  true\n}\n' "$kw"; } > "$TREE/tests/odd.bats"
  _commit base
  _story tests/odd.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  jq -e '.suites[0].files[0].skip_count == 1' "$ev" >/dev/null
}

# ===================================================================
# all listed files ran: controls
# ===================================================================

@test "all listed files ran, PASSED accepted (control)" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "all listed files ran and deleted bats also listed, PASSED" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "gone" "  true"
  _commit base
  git -C "$TREE" rm -q "tests/gone.bats"
  _commit "delete gone"
  _story tests/good.bats tests/gone.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "listed file in commit but absent on disk, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "phantom" "  true"
  _commit base
  rm "$TREE/tests/phantom.bats"
  _story tests/good.bats tests/phantom.bats
  _config
  _run_qa_no_scope
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "phantom.bats"
}

@test "listed file in commit but absent on disk, required scope refuses the run" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "phantom" "  true"
  _commit base
  rm "$TREE/tests/phantom.bats"
  _story tests/good.bats tests/phantom.bats
  _config
  _run_qa
  [ "$status" -eq 3 ] || { printf 'exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  local n
  n="$(grep -nF 'tests/phantom.bats' "$STORY" | head -1)"
  n="${n%%:*}"
  _err_has "tests/phantom.bats is in the reviewed commit but not on disk" \
    || { printf 'missing gone-from-disk message in stderr\n' >&2; return 1; }
  _err_has "it stands in line $n of the story file" \
    || { printf 'missing line number in stderr\n' >&2; return 1; }
  _err_has "restore the file in the checkout, or commit its deletion" \
    || { printf 'missing way-out in stderr\n' >&2; return 1; }
}

# ===================================================================
# same basename two folders
# ===================================================================

@test "same basename two folders, only one ran, gate refuses for other/" {
  _make_project
  _bats_file "$TREE/tests" "check" "  true"
  mkdir -p "$TREE/other"
  _bats_file "$TREE/other" "check" "  true"
  _commit base
  _story tests/check.bats other/check.bats
  _config
  # Hand-built evidence with only tests/check.bats: the gate must refuse
  # for other/check.bats (exact path, not suffix match).
  local ev="$TEST_TMP/evidence.json"
  jq -n --arg h "$HEAD_SHA" --arg tree "$TREE" --arg f "$TREE/tests/check.bats" \
    '{suites:[{name:"tier_1",command:"bats tests/check.bats",exit_code:0,duration_seconds:1,
      pass_count:1,fail_count:0,required:true,
      files:[{file:$f,exit_code:0,pass_count:1,fail_count:0,skip_count:0,timeout:false}]}],
     code_tree:$tree,tier:"tier_1",context:"local",wall_clock_seconds:1,head_sha:$h}' > "$ev"
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "other/check.bats"
}

# ===================================================================
# shared time budget
# ===================================================================

@test "shared time budget: late file times out, no PASSED" {
  _make_project
  _bats_file "$TREE/tests" "fast" "  sleep 1"
  _bats_file "$TREE/tests" "slow" "  sleep 60"
  _bats_file "$TREE/tests" "third" "  true"
  _commit base
  _story tests/fast.bats tests/slow.bats tests/third.bats
  _config_timeout 4
  _run_qa
  local ev="$(_qa_evidence)"
  jq -e '.suites[0].files | length == 3' "$ev" >/dev/null
  jq -e '.suites[0].files[] | select(.file | endswith("slow.bats")) | .timeout == true' "$ev" >/dev/null
  jq -e '.suites[0].files[] | select(.file | endswith("third.bats")) | .timeout == true' "$ev" >/dev/null
  # Total time below budget plus margin (jq comparison, no bc).
  jq -e '.suites[0].duration_seconds < 7' "$ev" >/dev/null
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _err_has "non-zero exit_code"
}

# ===================================================================
# hosts with a newer bats, or without a timeout command
# ===================================================================

# _bats_empty_exits_1: a bats that ends with 1 for a file without a test and
# prints its message on the line of the plan, as bats 1.14 does.
_bats_empty_exits_1() {
  local real
  real="$(PATH="${BATS_SAVED_PATH:-$PATH}" command -v bats)"
  mkdir -p "$TEST_TMP/newer-bats"
  cat > "$TEST_TMP/newer-bats/bats" <<STUB
#!/bin/sh
out="\$("$real" "\$@" 2>&1)"; rc=\$?
case "\$out" in
  *1..0) printf 'ERROR: Found no tests. (Try \`--allow-empty-suite\`?)1..0\n'; exit 1 ;;
esac
printf '%s\n' "\$out"
exit \$rc
STUB
  chmod +x "$TEST_TMP/newer-bats/bats"
  export BATS_SAVED_PATH="$TEST_TMP/newer-bats:${BATS_SAVED_PATH:-$PATH}"
}

# _run_qa_no_timeout: run the QA runner with a PATH that has every program of
# this host but timeout. Only this call gets that PATH: the folder is removed
# with the test, and bats still needs its own PATH afterwards.
_run_qa_no_timeout() {
  local from="${BATS_SAVED_PATH:-$PATH}" dir="$TEST_TMP/no-timeout" d old_ifs="$IFS"
  mkdir -p "$dir"
  IFS=:
  for d in $from; do
    IFS="$old_ifs"
    [ -d "$d" ] || continue
    # Earlier folders win: ln refuses a name that is there already.
    ln -s "$d"/* "$dir/" 2>/dev/null || true
  done
  IFS="$old_ifs"
  rm -f "$dir/timeout" "$dir/gtimeout"
  if [ -e "$dir/timeout" ] || [ ! -e "$dir/perl" ]; then
    echo "the PATH without timeout is not usable"; return 1
  fi
  PATH="$dir" BATS_SAVED_PATH="$dir" _run_qa
}

@test "newer bats: passing and empty file, QA gate names the empty file" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf '#!/usr/bin/env bats\n# no test\n' > "$TREE/tests/empty.bats"
  _commit base
  _story tests/good.bats tests/empty.bats
  _config
  _bats_empty_exits_1
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  # The real exit code stays with the file; no failure is made up.
  [ "$(jq -r '.suites[0].files[] | select(.file | endswith("empty.bats")) | "\(.exit_code) \(.fail_count)"' "$ev")" = "1 0" ]
  [ "$(jq -r '.suites[0] | "\(.exit_code) \(.pass_count) \(.fail_count)"' "$ev")" = "0 1 0" ]
  jq -e '.diagnostics | any(contains("empty.bats holds no test"))' "$ev" >/dev/null
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "tests/empty.bats: holds no test"
}

@test "newer bats: passing and empty file, check-merged evidence names the empty file" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf '#!/usr/bin/env bats\n# no test\n' > "$TREE/tests/empty.bats"
  _commit base
  _story tests/good.bats tests/empty.bats
  _config
  _bats_empty_exits_1
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  _gate_update "Test Automation" "$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ "$status" -ne 0 ]
  _assert_unchanged "Test Automation"
  _err_has "tests/empty.bats: holds no test"
}

@test "newer bats: a file that cannot be loaded stays a failure (control)" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf '#!/usr/bin/env bats\n@test "a" {\n  if\n}\n' > "$TREE/tests/broken.bats"
  _commit base
  _story tests/good.bats tests/broken.bats
  _config
  _bats_empty_exits_1
  _run_qa
  jq -e '.suites[0] | .exit_code != 0 and .fail_count > 0' "$(_qa_evidence)" >/dev/null
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _err_has "non-zero exit_code"
}

@test "no timeout command: a late file is marked and its processes are ended" {
  _make_project
  _bats_file "$TREE/tests" "fast" "  true"
  _bats_file "$TREE/tests" "slow" "  sleep 60 & echo \$! > '$TEST_TMP/slow.pid'; wait"
  _bats_file "$TREE/tests" "third" "  true"
  _commit base
  _story tests/fast.bats tests/slow.bats tests/third.bats
  _config_timeout 6
  _run_qa_no_timeout
  local ev="$(_qa_evidence)" pid
  [ -s "$TEST_TMP/slow.pid" ]
  pid="$(cat "$TEST_TMP/slow.pid")"
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid"
    echo "the late test was still running after the end of the run"; false
  fi
  [ "$(jq -c '[.suites[0].files[].timeout]' "$ev")" = "[false,true,true]" ]
  [ "$(jq -c '[.suites[0].files[].exit_code]' "$ev")" = "[0,124,124]" ]
  jq -e '.suites[0].timeout == true and .suites[0].duration_seconds < 10' "$ev" >/dev/null
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _err_has "non-zero exit_code"
}

@test "no timeout command: a late process that ignores the first signal is ended too" {
  _make_project
  _bats_file "$TREE/tests" "slow" "  (trap '' TERM; sh -c 'echo \$PPID' > '$TEST_TMP/slow.pid'; while :; do sleep 1; done) & wait"
  _commit base
  _story tests/slow.bats
  _config_timeout 4
  _run_qa_no_timeout
  local pid
  pid="$(cat "$TEST_TMP/slow.pid")"
  [ -n "$pid" ]
  if kill -0 "$pid" 2>/dev/null; then
    kill -9 "$pid"
    echo "the process is still running"; false
  fi
  [ "$(jq -c '.suites[0].files[0] | [.exit_code, .timeout]' "$(_qa_evidence)")" = "[124,true]" ]
}

@test "no timeout command: the exit code of a failed file is kept (control)" {
  _make_project
  _bats_file "$TREE/tests" "bad" "  false"
  _commit base
  _story tests/bad.bats
  _config
  _run_qa_no_timeout
  [ "$(jq -r '.suites[0].files[0] | "\(.exit_code) \(.fail_count) \(.timeout)"' "$(_qa_evidence)")" = "1 1 false" ]
}

# ===================================================================
# listed files: every path form, and proof of a deletion
# ===================================================================

# _record_mac FILE [JOB]: record the stubbed macOS run for FILE.
_record_mac() {
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "${2:-macos-bash32-suites}" \
    --file "$1" --repository "$GH_STUB_REPO"
}

# _sub_project: the project is the folder app inside its git repository.
_sub_project() {
  _make_project
  local repo="$TEST_TMP/repo"
  mkdir -p "$repo/app/tests"
  git -C "$repo" init -q 2>/dev/null
  git -C "$repo" config user.email fixture@example.invalid
  git -C "$repo" config user.name fixture
  TREE="$repo/app"
}

# _good_and_skipped: one file that runs and one whose tests are all skipped.
_good_and_skipped() {
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
}

# _story_line LINE...: a story whose File List holds these lines as they are.
_story_line() {
  _story FILELIST
  local line
  { while IFS= read -r line; do
      case "$line" in
        '- `FILELIST`') printf '%s\n' "$FILELIST_TEXT" ;;
        *) printf '%s\n' "$line" ;;
      esac
    done < "$STORY"; } > "$STORY.new"
  mv "$STORY.new" "$STORY"
}

# _list: ask the listing alone.
_list() {
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" bash "$RUNNER" --list-bats-files \
    --story-file "$STORY" --code-tree "$TREE" --config "$CONFIG"
}

_qa_refused() {
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
}

@test "project in a sub-folder: only skipped file, QA refused in both path forms" {
  _sub_project
  _good_and_skipped
  _config
  local form
  for form in tests/skipped.bats app/tests/skipped.bats; do
    _story "$form"
    _run_qa
    [ "$status" -eq 0 ]
    _qa_refused
    _err_has "tests/skipped.bats: all its tests were skipped"
  done
}

@test "project in a sub-folder: file that ran, QA PASSED in both path forms (control)" {
  _sub_project
  _good_and_skipped
  _config
  local form
  for form in tests/good.bats app/tests/good.bats; do
    _story "$form"
    _run_qa
    _gate_update "QA Tests" "$(_qa_evidence)"
    [ "$status" -eq 0 ]
    [ "$(_row_status "QA Tests")" = "PASSED" ]
  done
}

@test "project in a sub-folder: passing and skipped file, Test Automation refused" {
  _sub_project
  _good_and_skipped
  _config
  _story tests/good.bats tests/skipped.bats
  _run_qa
  _gate_update "Test Automation" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "Test Automation"
  _err_has "tests/skipped.bats: all its tests were skipped"
}

@test "project in a sub-folder: macOS record with the path from the repository top counts" {
  _sub_project
  _good_and_skipped
  _config
  _story tests/skipped.bats
  _run_qa
  _install_mac_gh_stub
  _mac_setup_success "app/tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  _record_mac "app/tests/skipped.bats"
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "other spellings of a path: skipped file refused, file that ran accepted" {
  _make_project
  _good_and_skipped
  _config
  local form
  for form in tests//F tests/./F tests/../tests/F ./tests/F "$TREE/tests/F"; do
    _story tests/good.bats "${form%F}skipped.bats"
    _run_qa
    [ "$status" -eq 0 ]
    _qa_refused
    _err_has "tests/skipped.bats: all its tests were skipped"
  done
  _story tests//good.bats
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
}

@test "every form of a File List line names its bats file" {
  _make_project
  _good_and_skipped
  _config
  local want="$TREE/tests/skipped.bats"
  for FILELIST_TEXT in \
    '- tests/skipped.bats' '* tests/skipped.bats (new)' '1. tests/skipped.bats' \
    '- [x] tests/skipped.bats' '- tests/skipped.bats: new tests' '- New: tests/skipped.bats, changed' \
    '- tests/good.bats -> tests/skipped.bats' '- tests/good.bats->tests/skipped.bats' \
    '- tests/good.bats→tests/skipped.bats' '| tests/skipped.bats | new |' 'tests/skipped.bats' \
    '- [the test](tests/skipped.bats)' '- **tests/skipped.bats**' '- `bats tests/skipped.bats`' \
    '- `scripts/a.sh` and tests/skipped.bats.' "$(printf '```\n# new\ntests/skipped.bats\n```')" \
    "$(printf -- '- tests/skipped.bats\r')"; do
    _story_line
    _list
    [ "$status" -eq 0 ] || { echo "listing failed for: $FILELIST_TEXT"; false; }
    case $'\n'"$output"$'\n' in
      *$'\n'"$want"$'\n'*) ;;
      *) echo "not listed: $FILELIST_TEXT"; echo "output: $output"; false ;;
    esac
  done
}

@test "names that only contain .bats are not taken for a test file (control)" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT="$(printf -- '- `.github/x.bats.tsv`\n- `tests/a.bats.orig`\n- `docs/bats.md`')"
  _story_line
  _list
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "line forms: the run executes what the gate asks for" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT='- [x] tests/good.bats: new tests'
  _story_line
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  FILELIST_TEXT="$(printf -- '- tests/good.bats\n- [x] tests/skipped.bats: new tests')"
  _story_line
  _run_qa
  _qa_refused
  _err_has "tests/skipped.bats: all its tests were skipped"
}

@test "a listed file that was never there is refused with path, reason and way out" {
  _make_project
  _good_and_skipped
  mkdir -p "$TREE/tests/folder.bats"
  _bats_file "$TREE/tests/folder.bats" "inner" "  true"
  _commit folder
  _config
  local bad
  # The run itself refuses such a list too, so the evidence is from before the wrong line.
  _story tests/good.bats
  _run_qa
  for bad in tests/skiped.bats 'tests/*.bats' ../elsewhere/x.bats /elsewhere/x.bats tests/folder.bats; do
    _story tests/good.bats "$bad"
    _qa_refused
    _err_has "$bad: "
    _err_has "correct the path in the File List"
  done
}

@test "product folder in the path: refused without the config, accepted with it" {
  _make_project
  _good_and_skipped
  _config
  _story tree/tests/good.bats
  _run_qa
  _qa_refused
  _err_has "tree/tests/good.bats: not found in the reviewed commit or its history"
  cp "$CONFIG" "$ROOT/.gaia/config/project-config.yaml"
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  _story tree/tests/good.bats tree/tests/skipped.bats
  _run_qa
  _qa_refused
  _err_has "tests/skipped.bats: all its tests were skipped"
}

@test "renamed file: the old name is proven deleted, the new one is checked" {
  _make_project
  _bats_file "$TREE/tests" "old" "  true"
  _commit base
  git -C "$TREE" mv tests/old.bats tests/new.bats
  _commit rename
  _config
  FILELIST_TEXT='- tests/old.bats -> tests/new.bats'
  _story_line
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  _err_has "NOTICE: tests/old.bats was deleted"
}

@test "path only in italics, as link text or in a sub-heading: skipped file refused" {
  _make_project
  _good_and_skipped
  _config
  for FILELIST_TEXT in \
    '- _tests/skipped.bats_' '- *tests/skipped.bats*' '- _see tests/skipped.bats_, new' \
    '- **_tests/skipped.bats_**' '- _tests/skipped.bats._' '- New:**tests/skipped.bats**' \
    '- [tests/skipped.bats](#note)' '- [`tests/skipped.bats`](#note)' '- [tests/skipped.bats][1]' \
    '- [_tests/skipped.bats_](#note)' '#### tests/skipped.bats' '#### New: `tests/skipped.bats`'; do
    FILELIST_TEXT="- tests/good.bats
$FILELIST_TEXT"
    _story_line
    _run_qa
    [ "$status" -eq 0 ] || { echo "run failed for: $FILELIST_TEXT"; false; }
    _qa_refused || { echo "not refused: $FILELIST_TEXT"; false; }
    _err_has "tests/skipped.bats" || { echo "not named: $FILELIST_TEXT"; false; }
  done
}

@test "link text and link target name one file once (control)" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT='- [good.bats](tests/good.bats) and _tests/good.bats_'
  _story_line
  _list
  [ "$output" = "$TREE/tests/good.bats" ]
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
}

@test "blanks before the File List heading: section is read, an indented heading does not end it" {
  _make_project
  _good_and_skipped
  _config
  _story tests/good.bats tests/skipped.bats
  local pad
  for pad in ' ' '  ' '   '; do
    awk -v p="$pad" '/^ *### File List/ { sub(/^ */, p) } { print }' "$STORY" > "$STORY.new"
    mv "$STORY.new" "$STORY"
    grep -q "^$pad### File List" "$STORY"
    _run_qa
    _qa_refused
    _err_has "tests/skipped.bats: all its tests were skipped"
    _err_lacks "no File List section"
  done
  FILELIST_TEXT="$(printf -- '- tests/good.bats\n ## Later\n- tests/skipped.bats')"
  _story_line
  _list
  _line_has 1 "$TREE/tests/skipped.bats"
}

@test "story without a File List section: gate prints a notice and does not refuse" {
  _make_project
  _good_and_skipped
  _config
  _story tests/good.bats
  _run_qa
  sed 's/^### File List/### Files Affected/' "$STORY" > "$STORY.new"
  mv "$STORY.new" "$STORY"
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  _err_has "NOTICE: the story has no File List section"
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "bare file name in a remark: settled by exactly one listed path" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT='- tests/good.bats (good.bats has one new test)'
  _story_line
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  # The name before its path, and in a command.
  FILELIST_TEXT="$(printf -- '- `scripts/a.sh`, see good.bats\n- `cd tests && bats good.bats`\n- tests/good.bats')"
  _story_line
  _list
  [ "$output" = "$TREE/tests/good.bats" ]
}

@test "bare file name in a remark: the skipped file it names still refuses" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT="$(printf -- '- tests/good.bats\n- tests/skipped.bats (skipped.bats needs docker)')"
  _story_line
  _run_qa
  _qa_refused
  _err_has "tests/skipped.bats: all its tests were skipped"
}

@test "bare file name of no listed path is refused" {
  _make_project
  _good_and_skipped
  _config
  # The run itself refuses such a list too, so the evidence is from before the remark.
  _story tests/good.bats
  _run_qa
  FILELIST_TEXT='- tests/good.bats (see also skipped.bats)'
  _story_line
  _qa_refused
  _err_has "skipped.bats: not found in the reviewed commit"
}

@test "bare file name that several files have is refused, listed or not" {
  _make_project
  mkdir -p "$TREE/tests/b"
  _bats_file "$TREE/tests" "x" "  true"
  _bats_file "$TREE/tests/b" "x" "  true"
  _bats_file "$TREE/tests" "y" "  true"
  cp "$TREE/tests/y.bats" "$TREE/tests/b/my y.bats"
  _commit base
  _config
  # Two listed paths have the name.
  FILELIST_TEXT="$(printf -- '- tests/x.bats\n- tests/b/x.bats\n- see x.bats')"
  _story_line
  _list
  _line_has 2 "REFUSED:x.bats: the file name alone does not say which file"
  # One listed path has it, but so has a file that is not listed.
  FILELIST_TEXT="$(printf -- '- tests/x.bats\n- x.bats')"
  _story_line
  _list
  _line_has 1 "REFUSED:x.bats: the file name alone does not say which file"
  FILELIST_TEXT="$(printf -- '- tests/y.bats\n- tests/b/my y.bats')"
  _story_line
  _list
  _line_has 1 "REFUSED:y.bats: the file name alone does not say which file"
}

@test "bare file name of a proven deleted file is settled, of a moved one refused" {
  _make_project
  _good_and_skipped
  _bats_file "$TREE/tests" "old" "  true"
  _commit add
  git -C "$TREE" rm -q tests/old.bats
  _commit remove
  _config
  FILELIST_TEXT='- tests/old.bats (old.bats is obsolete)'
  _story_line
  _list
  [ "$output" = "DELETED:$TREE/tests/old.bats" ]
  mkdir -p "$TREE/moved"
  _bats_file "$TREE/moved" "old" '  skip "no docker"'
  _commit moved
  _list
  _line_has 1 "REFUSED:old.bats: the file name alone does not say which file"
  # Old and new path listed: still two files have the name.
  FILELIST_TEXT='- tests/old.bats -> moved/old.bats (old.bats moved)'
  _story_line
  _list
  _line_has 2 "REFUSED:old.bats: the file name alone does not say which file"
}

@test "the word .bats and a pattern in a remark: passed over with a notice" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT="$(printf -- '- tests/good.bats (runs with `tests/*.bats`)\n- `scripts/a.sh`: all .bats files, also "*.bats"')"
  _story_line
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  _err_has "NOTICE: tests/*.bats in the File List is a pattern"
  _err_has "NOTICE: the word .bats in the File List names no file"
}

@test "the word .bats and a pattern in a remark: a skipped file still refuses" {
  _make_project
  _good_and_skipped
  _config
  FILELIST_TEXT="$(printf -- '- tests/good.bats\n- tests/skipped.bats (a .bats file, runs with `tests/*.bats`)')"
  _story_line
  _run_qa
  _qa_refused
  _err_has "tests/skipped.bats: all its tests were skipped"
}

@test "a pattern as the entry itself is refused, it could hide a skipped file" {
  _make_project
  _good_and_skipped
  _config
  local entry
  for entry in '- `tests/skip*.bats`' '- tests/*.bats' '- New: `tests/skip*.bats` (new)' '- [x] `tests/skip*.bats`' \
    '| `tests/skip*.bats` | new |' '- tests/good.bats, `tests/skip*.bats`' '- tests/good.bats and `tests/skip*.bats`' \
    '- `bats tests/skip*.bats`' 'tests/s*.bats' '- skip*ed.bats' '- *ped.bats'; do
    FILELIST_TEXT="- tests/good.bats
$entry"
    _story_line
    _list
    case "$output" in *REFUSED:*) ;; *) echo "not refused: $entry"; echo "$output"; false ;; esac
  done
}

@test "file name with brackets: accepted when it ran, refused when skipped" {
  _make_project
  _bats_file "$TREE/tests" "a[1]" "  true"
  _bats_file "$TREE/tests" "[id]" "  true"
  _bats_file "$TREE/tests" "s[1]" '  skip "no docker"'
  _bats_file "$TREE/tests" "p(1)" '  skip "no docker"'
  _commit base
  _config
  FILELIST_TEXT="$(printf -- '- tests/a[1].bats\n- `tests/[id].bats`\n- [a](tests/a[1].bats)')"
  _story_line
  _run_qa
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  local bad
  for bad in 'tests/s[1].bats' 'tests/p(1).bats'; do
    FILELIST_TEXT="- tests/a[1].bats
- $bad"
    _story_line
    _run_qa
    _qa_refused
    _err_has "$bad: all its tests were skipped"
  done
  # Not there: refused with its whole name, never read as the word .bats.
  FILELIST_TEXT="$(printf -- '- tests/a[1].bats\n- tests/n[1].bats\n- tests/n(2).bats\n- tests/n .bats')"
  _story_line
  _list
  _line_has 1 "REFUSED:tests/n[1].bats: "
  _line_has 2 "REFUSED:tests/n(2).bats: "
  _line_has 3 "REFUSED:.bats: "
}

@test "listed file of another folder of the repository: the message says so" {
  _sub_project
  mkdir -p "$TEST_TMP/repo/lib/tests"
  _bats_file "$TEST_TMP/repo/lib/tests" "other" "  true"
  _good_and_skipped
  git -C "$TEST_TMP/repo" add -A
  _commit lib
  _config
  local form
  for form in lib/tests/other.bats ../lib/tests/other.bats "$TEST_TMP/repo/lib/tests/other.bats"; do
    _story tests/good.bats
    _run_qa
    _story tests/good.bats "$form"
    _qa_refused
    _err_has "$form: this file lies in another folder of the repository (lib/tests/other.bats), outside the project folder app"
    _err_has "keep the entry and review from the top of the repository"
    _err_lacks "remove the mention"
  done
  # The way out it names works, and checks the other folder's file too.
  TREE="$TEST_TMP/repo"
  _story app/tests/good.bats lib/tests/other.bats
  _run_qa
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  _story app/tests/good.bats lib/tests/other.bats app/tests/skipped.bats
  _run_qa
  _qa_refused
  _err_has "app/tests/skipped.bats: all its tests were skipped"
}

@test "deletion on a merged side branch is proven, in a shallow clone it is not" {
  _make_project
  _good_and_skipped
  git -C "$TREE" checkout -q -b side
  _bats_file "$TREE/tests" "gone" "  true"
  _commit add
  git -C "$TREE" rm -q tests/gone.bats
  _commit remove
  git -C "$TREE" checkout -q -
  git -C "$TREE" merge -q --no-ff -m merge side
  HEAD_SHA="$(git -C "$TREE" rev-parse HEAD)"
  _config
  _story tests/good.bats tests/gone.bats
  _list
  _line_has 1 "DELETED:$TREE/tests/gone.bats"
  git clone -q --depth 1 "file://$TREE" "$TEST_TMP/shallow" 2>/dev/null
  TREE="$TEST_TMP/shallow"
  _list
  [ "$status" -eq 0 ]
  _line_has 1 "REFUSED:tests/gone.bats: not found"
}

@test "outside git a missing file is refused, its deletion cannot be proven" {
  _make_project
  _config
  TREE="$TEST_TMP/plain"
  mkdir -p "$TREE/tests"
  _bats_file "$TREE/tests" "good" "  true"
  _story tests/good.bats tests/gone.bats
  run --separate-stderr env GIT_CEILING_DIRECTORIES="$TEST_TMP" bash "$RUNNER" --list-bats-files \
    --story-file "$STORY" --code-tree "$TREE"
  [ "$status" -eq 0 ]
  _line_has 0 "$TREE/tests/good.bats"
  _line_has 1 "REFUSED:tests/gone.bats: not on disk"
}

@test "QA evidence of an older commit is refused, also with sha none" {
  _make_project
  _bats_file "$TREE/tests" "a" "  true"
  _commit base
  _story tests/a.bats
  _config
  _run_qa
  local old="$HEAD_SHA"
  _bats_file "$TREE/tests" "a" "  skip x"
  _commit two
  _qa_refused
  _err_has "the execution evidence is for commit $old"
  HEAD_SHA=none
  _qa_refused
  _err_has "the execution evidence is for commit $old"
}

@test "macOS record of another repository is refused, of this one accepted" {
  _make_project
  _good_and_skipped
  _config
  _story tests/skipped.bats
  _run_qa
  git -C "$TREE" remote add origin https://github.com/someone/else.git
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  _record_mac "tests/skipped.bats"
  [ "$status" -eq 0 ]
  _qa_refused
  _err_has "belongs to another repository"
  git -C "$TREE" remote add upstream "git@github.com:$GH_STUB_REPO.git"
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
}

@test "report over two tiers: criterion named only when no tier ran its test" {
  _make_project
  _good_and_skipped
  _story tests/good.bats tests/skipped.bats
  printf '{"entries":[{"ac":"AC1","file":"tests/good.bats","test":"good"},{"ac":"AC2","file":"tests/skipped.bats","test":"skipped"}]}\n' > "$STORY_DIR/test-ac-map.json"
  local ev="$TEST_TMP/evidence.json" ran
  # AC1: skipped in the first tier, executed in the second. AC2: skipped in both.
  jq -n --arg h "$HEAD_SHA" --arg tree "$TREE" '
    def f($n; $p; $s): {file: "\($tree)/tests/\($n).bats", exit_code: 0, pass_count: $p, fail_count: 0,
      skip_count: $s, skipped_tests: (if $s > 0 then [{name: $n, reason: "x"}] else [] end), timeout: false};
    {suites: [
      {name: "tier_1", command: "bats", exit_code: 0, pass_count: 0, fail_count: 0, files: [f("good"; 0; 1), f("skipped"; 0; 1)]},
      {name: "tier_2", command: "bats", exit_code: 0, pass_count: 1, fail_count: 0, files: [f("good"; 1; 0), f("skipped"; 0; 1)]}],
     code_tree: $tree, head_sha: $h}' > "$ev"
  run --separate-stderr bash "$RUNNER" --format-per-file-report --evidence "$ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  _out_has "Criteria whose only mapped tests were skipped"
  _out_has "- AC2"
  _out_lacks "- AC1"
  _out_has "tests/good.bats: 1 executed, 0 skipped (tier_2)"
}

# ===================================================================
# macOS CI: record-ac-evidence.sh ci-bats-file
# ===================================================================

@test "macOS CI: record with full-path label succeeds" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _out_has "ev-"
  local record="$STORY_DIR/ac-evidence.json"
  [ -f "$record" ]
  [ "$(jq -r '.entries[0].kind' "$record")" = "ci-bats-file" ]
  [ "$(jq -r '.entries[0].file' "$record")" = "plugins/gaia/tests/good.bats" ]
  [ "$(jq '.entries[0].pass_count' "$record")" = "1" ]
  [ "$(jq '.entries[0].fail_count' "$record")" = "0" ]
  [ "$(jq '.entries[0].skip_count' "$record")" = "0" ]
}

@test "macOS CI: component-partition file has no individual section" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  # Log with only the group "scripts-lib component tests" holding mixed results.
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "scripts-lib component tests" "$(printf '1..3\nok 1 lib-a test\nok 2 lib-b test\nok 3 some-script test')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/scripts/lib/some-script.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "no individual section"
  _err_has "component partition"
  _nothing_recorded
}

@test "macOS CI: new gh escape-sequence handling, two calls" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  export GH_STUB_LOG_MODE="escape"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _out_has "ev-"
  # Two calls to the logs endpoint: first without flag, second with it.
  local calls
  calls="$(_gh_log_calls)"
  [ "$calls" -eq 2 ]
  grep -q 'allow-escape-sequences' "$GH_STUB_CALL_LOG"
}

@test "macOS CI: old gh prints log on first call, one call without flag" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  export GH_STUB_LOG_MODE="direct"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _out_has "ev-"
  # One call to the logs endpoint, no flag.
  local calls
  calls="$(_gh_log_calls)"
  [ "$calls" -eq 1 ]
  if grep -q 'allow-escape-sequences' "$GH_STUB_CALL_LOG"; then
    printf 'expected no --allow-escape-sequences call in log\n' >&2
    return 1
  fi
}

@test "macOS CI: expired log refuses, one call" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  export GH_STUB_LOG_MODE="expired"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "expired"
  _nothing_recorded
  local calls
  calls="$(_gh_log_calls)"
  [ "$calls" -eq 1 ]
}

@test "macOS CI: ubuntu label with macOS log, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:ubuntu-latest"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "macos"
  _nothing_recorded
}

@test "macOS CI: macOS label with Linux log, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  _make_job_log "$GH_STUB_DIR/logs" "Linux" \
    "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "macOS"
  _nothing_recorded
}

@test "macOS CI: job failed, refused with reason" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:failure:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "plugins/gaia/tests/good.bats" "$(printf '1..1\nnot ok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "failure"
  _nothing_recorded
}

@test "macOS CI: section without executed test, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..0')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "no executed test"
  _nothing_recorded
}

@test "macOS CI: failed test in section, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..2\nok 1 passing\nnot ok 2 failing')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "fail"
  _nothing_recorded
}

@test "macOS CI: plan line mismatch, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  # Plan says 3 tests but only 1 result line.
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..3\nok 1 only-one')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "plan"
  _nothing_recorded
}

@test "macOS CI: duplicate section labels, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  # Two sections with the same label.
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')" \
    "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _err_has "duplicate"
  _nothing_recorded
}

@test "macOS CI: verify re-reads ci-bats-file entry" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -eq 0 ]
  _out_has "match"
}

# ===================================================================
# gate reads ac-evidence.json for macOS file
# ===================================================================

@test "gate reads ac-evidence for macOS file, counts as run" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record through the real recorder so the digest is valid.
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "macOS run for another commit does not count" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit first
  local first_sha="$HEAD_SHA"
  printf '# second\n' >> "$TREE/tests/good.bats"
  _commit second
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record the macOS entry against the FIRST commit via a different PR.
  _install_mac_gh_stub
  local other_head
  other_head="$(printf '%040d' 77)"
  _mac_stub_run "success" "$other_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$other_head" "$first_sha"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # The gate row is for HEAD_SHA (second commit); the entry is for first_sha.
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "skipped.bats"
}

@test "macOS run for another file does not count" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record a macOS entry for a DIFFERENT file (tests/other.bats).
  _install_mac_gh_stub
  _mac_setup_success "tests/other.bats" "$(printf '1..1\nok 1 other')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/other.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "skipped.bats"
}

@test "macOS entry edited by hand refused at gate" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record a valid entry first.
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Tamper with pass_count — the digest no longer matches.
  local record="$STORY_DIR/ac-evidence.json"
  local tmpj="$record.tmp.$$"
  jq '.entries[0].pass_count = 999' "$record" > "$tmpj" && mv "$tmpj" "$record"
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "digest"
}

# ===================================================================
# only one listed file, skipped here, valid macOS record → PASSED
# ===================================================================

@test "macOS record covers skipped file, QA Tests PASSED" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "macOS record covers skipped file, check-merged TA PASSED" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  local ev="$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ -f "$ev" ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _gate_update "Test Automation" "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "Test Automation")" = "PASSED" ]
}

@test "macOS record covers skipped file, Test Review PASSED" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  local out_dir="$TEST_TMP/cm-out"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$CHECK_MERGED" "$KEY" --commit "$HEAD_SHA" --code-tree "$TREE" \
    --story-file "$STORY" --config "$CONFIG" --out-dir "$out_dir"
  local ev="$out_dir/$KEY-$HEAD_SHA-check-merged-evidence.json"
  [ -f "$ev" ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # TA must be PASSED first.
  _gate_update "Test Automation" "$ev" || true
  _force_gate_passed "Test Automation" "$HEAD_SHA"
  _gate_update "Test Review" "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "Test Review")" = "PASSED" ]
}

@test "macOS record covers skipped file, phase2 PASSED" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _phase2_run tests/skipped.bats
  [ "$(_row_status "Test Automation")" = "PASSED" ]
}

# ===================================================================
# two skipped files, only one has a valid macOS record
# ===================================================================

@test "two skipped files, one macOS record, gate names the other" {
  _make_project
  _bats_file "$TREE/tests" "skip_a" '  skip "no docker"'
  _bats_file "$TREE/tests" "skip_b" '  skip "no gpu"'
  _commit base
  _story tests/skip_a.bats tests/skip_b.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record macOS for skip_a only.
  _install_mac_gh_stub
  _mac_setup_success "tests/skip_a.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skip_a.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  # Only skip_b should be named (skip_a has a valid macOS record).
  _err_has "skip_b.bats"
  _err_lacks "skip_a.bats"
}

# ===================================================================
# ci-bats-file without --pull-request (run for the commit itself)
# ===================================================================

@test "ci-bats-file without pull-request, matching head, QA Tests PASSED" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/skipped.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "ci-bats-file without pull-request, different head, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  local other_head
  other_head="$(printf '%040d' 99)"
  _mac_setup_no_pr "tests/skipped.bats" "$(printf '1..1\nok 1 good')" "$other_head"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "skipped.bats"
}

# ===================================================================
# per-file also without --require-story-scope
# ===================================================================

@test "per-file evidence also produced without --require-story-scope" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  WORKDIR="$TEST_TMP/run"
  mkdir -p "$WORKDIR"
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --story-key "$KEY" --workdir "$WORKDIR" --config "$CONFIG" \
    --context local --story-file "$STORY" --code-tree "$TREE"
  [ "$status" -eq 0 ]
  local ev="$WORKDIR/execution-evidence.json"
  jq -e '.suites[0] | has("files")' "$ev" >/dev/null
  jq -e '.suites[0].files[0].file | endswith("good.bats")' "$ev" >/dev/null
}

# ===================================================================
# --list-bats-files mode
# ===================================================================

@test "list-bats-files: bats file plus Go test, Go silently skipped" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  printf 'package a\n' > "$TREE/tests/a_test.go"
  _commit base
  _story tests/good.bats tests/a_test.go
  _config
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --list-bats-files --story-file "$STORY" --code-tree "$TREE" --config "$CONFIG"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
  _line_has 0 "/tests/good.bats"
}

@test "list-bats-files: existing bats plus deleted bats" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "gone" "  true"
  _commit base
  git -C "$TREE" rm -q "tests/gone.bats"
  _commit "delete gone"
  _story tests/good.bats tests/gone.bats
  _config
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --list-bats-files --story-file "$STORY" --code-tree "$TREE" --config "$CONFIG"
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 2 ]
  _line_has 0 "/tests/good.bats"
  _line_has 1 "DELETED:"
  _line_has 1 "gone.bats"
}

# ===================================================================
# bridge evidence
# ===================================================================

@test "bridge evidence with listed bats file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  local ev="$TEST_TMP/bridge-evidence.json"
  printf '{"suites":[{"name":"bridge","command":"bridge","exit_code":0,"duration_seconds":1,"pass_count":1,"fail_count":0,"required":true}],"tier":"bridge","context":"local","wall_clock_seconds":1,"bridge_used":true,"head_sha":"%s"}\n' "$HEAD_SHA" > "$ev"
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "good.bats"
  _err_has "no per-file result"
  _err_has "capture the evidence again"
}

# ===================================================================
# story without File List section (control)
# ===================================================================

@test "story without File List section, QA Tests gate works (control)" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  # Create a story without a File List section.
  local D="$ROOT/.gaia/artifacts/implementation-artifacts/epic-fixture/$KEY-demo"
  STORY_DIR="$D"
  mkdir -p "$D/reviews"
  printf '# report\n' > "$D/reviews/report.md"
  STORY="$D/story.md"
  REPORT="$D/reviews/report.md"
  { printf -- '---\ntemplate: '\''story'\''\nkey: "%s"\nstatus: review\n---\n\n# Story\n\n## Acceptance Criteria\n\n- [x] **AC1:** Given a, when b, then c.\n\n## Review Gate\n\n| Review | Status | Report | Reviewed SHA |\n|---|---|---|---|\n' "$KEY"
    for g in "Code Review" "QA Tests" "Security Review" "Test Automation" "Test Review" "Performance Review"; do
      printf '| %s | UNVERIFIED | --- | absent |\n' "$g"
    done
  } > "$STORY"
  _config
  # Hand-built evidence: a passing run with no per-file data.
  local ev="$TEST_TMP/evidence.json"
  printf '{"suites":[{"name":"tier_1","command":"bats tests/","exit_code":0,"duration_seconds":1,"pass_count":1,"fail_count":0,"required":true}],"tier":"tier_1","context":"local","wall_clock_seconds":1,"head_sha":"%s"}\n' "$HEAD_SHA" > "$ev"
  _gate_update "QA Tests" "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# report: criterion by skipped test (single file, passing + skipped)
# ===================================================================

@test "criterion in file with passing and skipped test, report names it" {
  _make_project
  _multi_bats_file "$TREE/tests" "mixed" \
    "passing test" "  true" \
    "skipped test" '  skip "needs network"'
  _commit base
  _story tests/mixed.bats
  _config
  mkdir -p "$STORY_DIR"
  printf '{"entries":[{"ac":"AC1","file":"tests/mixed.bats","test":"passing test"},{"ac":"AC2","file":"tests/mixed.bats","test":"skipped test"}]}\n' > "$STORY_DIR/test-ac-map.json"
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  _gate_update "QA Tests" "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
  # The report names AC2 with the test name and reason.
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  _out_has "AC2"
  _out_has "skipped test"
  _out_has "needs network"
  # AC1 must NOT appear as a skipped criterion.
  _out_nomatch 'AC1.*skipped'
}

@test "criterion only by skipped test in all-skipped file, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  mkdir -p "$STORY_DIR"
  printf '{"entries":[{"ac":"AC1","file":"tests/good.bats","test":"good"},{"ac":"AC2","file":"tests/skipped.bats","test":"skipped"}]}\n' > "$STORY_DIR/test-ac-map.json"
  _run_qa
  [ "$status" -eq 0 ]
  _snapshot_story
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "skipped.bats"
}

# ===================================================================
# per-file report shows executed and skipped per file
# ===================================================================

@test "per-file report lists executed and skipped counts per file" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  _out_has "- tests/good.bats: 1 executed, 0 skipped"
  _out_has "- tests/skipped.bats: 0 executed, 1 skipped"
  _out_has "no docker"
}

@test "per-file report lists macOS counts separately" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)" pr_head
  pr_head="$(_mac_pr_head)"
  # Tier pass_count must stay 1 (skips not counted as passed).
  local ev_pass
  ev_pass="$(jq -r '.suites[0].pass_count' "$ev")"
  [ "$ev_pass" -eq 1 ]
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  # This host: good.bats ran, skipped.bats has 0 executed.
  _out_has "- tests/good.bats: 1 executed, 0 skipped"
  _out_has "- tests/skipped.bats: 0 executed, 1 skipped"
  # macOS record: full line for skipped.bats.
  _out_has "- tests/skipped.bats: 1 executed, 0 skipped (macOS run 5000, job macos-bash32-suites, commit $pr_head)"
}

# ===================================================================
# endswith path match false positive
# ===================================================================

@test "suffix match false positive: vendor/tests/a.bats is not tests/a.bats" {
  _make_project
  mkdir -p "$TREE/tests" "$TREE/vendor/tests"
  _bats_file "$TREE/tests" "check" "  true"
  _bats_file "$TREE/vendor/tests" "check" "  true"
  _commit base
  # Story lists tests/check.bats.  Evidence has ONLY vendor/tests/check.bats.
  _story tests/check.bats
  _config
  local ev="$TEST_TMP/evidence.json"
  jq -n --arg h "$HEAD_SHA" --arg tree "$TREE" --arg f "$TREE/vendor/tests/check.bats" \
    '{suites:[{name:"tier_1",command:"bats",exit_code:0,duration_seconds:1,
      pass_count:1,fail_count:0,required:true,
      files:[{file:$f,exit_code:0,pass_count:1,fail_count:0,skip_count:0,timeout:false}]}],
     code_tree:$tree,tier:"tier_1",context:"local",wall_clock_seconds:1,head_sha:$h}' > "$ev"
  _snapshot_story
  _gate_update "QA Tests" "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "check.bats"
}

# ===================================================================
# runner file missing, gate must refuse
# ===================================================================

@test "runner file missing, gate refuses instead of accepting" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  _snapshot_story
  # Copy the entire plugin tree so the gate finds all its dependencies,
  # then remove ONLY qa-test-runner.sh.
  local copy_root="$TEST_TMP/plugin-copy"
  cp -r "$PLUGIN" "$copy_root"
  rm -f "$copy_root/scripts/review-common/qa-test-runner.sh"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$copy_root/scripts/review-gate.sh" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$ev"
  # Without the runner the files cannot be listed, so nothing is proven.
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "qa-test-runner.sh) is not installed"
}

# ===================================================================
# empty sha_arg when --sha omitted
# ===================================================================

@test "sha omitted: macOS check-record uses HEAD, not empty string" {
  _make_project
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record macOS entry for HEAD.
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Call gate WITHOUT --sha.  The row will be bound to HEAD.
  # Without --sha the record is looked up for HEAD.
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# only first entry of a file is read
# ===================================================================

@test "file in two tiers: second tier has executed tests, gate accepts" {
  _make_project
  _bats_file "$TREE/tests" "shared" "  true"
  _commit base
  _story tests/shared.bats
  _config
  # Evidence where tests/shared.bats appears in two tier entries:
  # first with pass=0 (all skipped), second with pass=1.
  local ev="$TEST_TMP/evidence.json"
  jq -n --arg h "$HEAD_SHA" --arg tree "$TREE" --arg f "$TREE/tests/shared.bats" \
    '{suites:[
       {name:"tier_1",command:"bats tests/",exit_code:0,duration_seconds:1,
        pass_count:0,fail_count:0,skip_count:1,required:true,
        files:[{file:$f,exit_code:0,pass_count:0,fail_count:0,skip_count:1,timeout:false}]},
       {name:"tier_2",command:"bats tests/",exit_code:0,duration_seconds:1,
        pass_count:1,fail_count:0,skip_count:0,required:false,
        files:[{file:$f,exit_code:0,pass_count:1,fail_count:0,skip_count:0,timeout:false}]}
     ],code_tree:$tree,tier:"tier_1",context:"local",wall_clock_seconds:2,head_sha:$h}' > "$ev"
  _gate_update "QA Tests" "$ev"
  # The entries of all tiers count, not only the first one.
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# path with space breaks argument splitting
# ===================================================================

@test "repository path with a space works for the gate check" {
  _make_project
  local TREE_SPACE="$TEST_TMP/my repo"
  mkdir -p "$TREE_SPACE/tests"
  git -C "$TREE_SPACE" init -q 2>/dev/null
  git -C "$TREE_SPACE" config user.email fixture@example.invalid
  git -C "$TREE_SPACE" config user.name fixture
  git -C "$TREE_SPACE" config commit.gpgsign false
  _bats_file "$TREE_SPACE/tests" "good" "  true"
  git -C "$TREE_SPACE" add -A
  git -C "$TREE_SPACE" -c commit.gpgsign=false commit -q --allow-empty -m fixture 2>/dev/null
  local space_sha
  space_sha="$(git -C "$TREE_SPACE" rev-parse HEAD)"
  _story tests/good.bats
  local ev="$TEST_TMP/evidence.json"
  jq -n --arg h "$space_sha" --arg tree "$TREE_SPACE" --arg f "$TREE_SPACE/tests/good.bats" \
    '{suites:[{name:"tier_1",command:"bats",exit_code:0,duration_seconds:1,
      pass_count:1,fail_count:0,required:true,
      files:[{file:$f,exit_code:0,pass_count:1,fail_count:0,skip_count:0,timeout:false}]}],
     code_tree:$tree,tier:"tier_1",context:"local",wall_clock_seconds:1,head_sha:$h}' > "$ev"
  # The path must reach the listing as one argument.
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$space_sha" --repo "$TREE_SPACE" --report "$REPORT" \
    --execution-evidence "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# listed file not in commit, NOTICE expected
# ===================================================================

@test "listed file not in commit prints NOTICE" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "phantom" "  true"
  _commit base
  git -C "$TREE" rm -q "tests/phantom.bats"
  _commit "delete phantom"
  _story tests/good.bats tests/phantom.bats
  _config
  local ev="$TEST_TMP/evidence.json"
  jq -n --arg h "$HEAD_SHA" --arg tree "$TREE" --arg f "$TREE/tests/good.bats" \
    '{suites:[{name:"tier_1",command:"bats",exit_code:0,duration_seconds:1,
      pass_count:1,fail_count:0,required:true,
      files:[{file:$f,exit_code:0,pass_count:1,fail_count:0,skip_count:0,timeout:false}]}],
     code_tree:$tree,tier:"tier_1",context:"local",wall_clock_seconds:1,head_sha:$h}' > "$ev"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$ev"
  # Gate accepts (phantom.bats is MISSING, only good ran).
  [ "$status" -eq 0 ]
  # stderr must name the skipped file as NOTICE.
  _err_has "phantom.bats"
  _err_has "NOTICE"
}

# ===================================================================
# .git file (linked worktree) not detected
# ===================================================================

@test "list-bats-files in a linked worktree detects the commit" {
  _make_project
  # Need an initial commit before creating a worktree.
  _bats_file "$TREE/tests" "good" "  true"
  _commit "initial with good.bats"
  # Create a linked worktree on a new branch.
  local wt="$TEST_TMP/linked-wt"
  git -C "$TREE" worktree add -q -b wt-branch "$wt" HEAD
  # In the linked worktree, .git is a FILE, not a directory.
  if [ -d "$wt/.git" ]; then
    printf '.git is a directory, not a file — test not applicable\n' >&2
    git -C "$TREE" worktree remove "$wt" 2>/dev/null || true
    return 1
  fi
  local wt_sha
  wt_sha="$(git -C "$wt" rev-parse HEAD)"
  _story tests/good.bats
  _config
  # Scenario: a file in the commit but deleted from disk. In a worktree
  # where .git is a file, [ -d .git ] fails and the blob check is skipped.
  rm -f "$wt/tests/good.bats"
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --list-bats-files --story-file "$STORY" --code-tree "$wt" \
    --commit "$wt_sha" --config "$CONFIG"
  [ "$status" -eq 0 ]
  # The file IS in the commit (wt_sha). It should be listed, not MISSING.
  _out_lacks "MISSING"
  _line_has 0 "good.bats"
  # Cleanup worktree.
  git -C "$TREE" worktree remove "$wt" 2>/dev/null || true
}

# ===================================================================
# bad commit makes everything MISSING, gate accepts
# ===================================================================

@test "list-bats-files with invalid commit fails instead of MISSING" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  local bad_sha="0000000000000000000000000000000000000000"
  run --separate-stderr env CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$RUNNER" --list-bats-files --story-file "$STORY" --code-tree "$TREE" \
    --commit "$bad_sha" --config "$CONFIG"
  # Nothing can be looked up in an unknown commit, so the listing fails.
  [ "$status" -ne 0 ]
  _err_has "does not resolve in the code tree"
}

# ===================================================================
# criterion listed when ANY test skipped, not ALL
# ===================================================================

@test "criterion with passing and skipped test not listed as only-skipped" {
  _make_project
  _multi_bats_file "$TREE/tests" "both" \
    "passing test" "  true" \
    "skipped test" '  skip "no gpu"'
  _commit base
  _story tests/both.bats
  _config
  mkdir -p "$STORY_DIR"
  # AC1 maps to BOTH tests: one passes, one is skipped.
  printf '{"entries":[{"ac":"AC1","file":"tests/both.bats","test":"passing test"},{"ac":"AC1","file":"tests/both.bats","test":"skipped test"}]}\n' > "$STORY_DIR/test-ac-map.json"
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  # One test of AC1 was skipped and another one passed: AC1 is not listed.
  _out_nomatch 'AC1.*skipped'
}

# ===================================================================
# report format
# ===================================================================

@test "per-file report shows relative path with dash prefix" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY" --code-tree "$TREE"
  [ "$status" -eq 0 ]
  _out_has "- tests/good.bats: 1 executed, 0 skipped"
}

# ===================================================================
# macOS lines listed without commit check
# ===================================================================

@test "per-file report does not list macOS entry for wrong commit" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit first
  local first_sha="$HEAD_SHA"
  printf '# second\n' >> "$TREE/tests/good.bats"
  _commit second
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Record macOS entry for the FIRST commit.
  _install_mac_gh_stub
  local other_head
  other_head="$(printf '%040d' 77)"
  _mac_stub_run "success" "$other_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$other_head" "$first_sha"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  # The report should NOT list the macOS entry because it is for first_sha,
  # not for HEAD_SHA (second commit).
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  # The record belongs to another commit.
  _out_lacks "macOS run"
}

# ===================================================================
# stdin consumed by bats in per-file loop
# ===================================================================

@test "per-file loop: bats test reading stdin does not swallow next file" {
  _make_project
  # First file reads from stdin (swallows input).
  local kw="@test"
  { printf '#!/usr/bin/env bats\n'
    printf '%s "stdin reader" {\n  read -r line < /dev/stdin || true\n  true\n}\n' "$kw"
  } > "$TREE/tests/reader.bats"
  _bats_file "$TREE/tests" "second" "  true"
  _commit base
  _story tests/reader.bats tests/second.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  # reader.bats reads its input; that must not swallow the list of files.
  jq -e '.suites[0].files | length == 2' "$ev" >/dev/null
  jq -e '.suites[0].files[] | select(.file | endswith("second.bats")) | .pass_count == 1' "$ev" >/dev/null
}

# ===================================================================
# planned file all-skipped not in File List, PASSED
# ===================================================================

@test "phase2: planned file all-skipped not in File List, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  # Story lists only good.bats (NOT skipped.bats).
  _story tests/good.bats
  # phase2 plans BOTH files.
  _phase2_run tests/good.bats tests/skipped.bats
  # The gate checks the File List, which has only good.bats, so phase2 itself
  # refuses the planned skipped.bats.
  [ "$(_row_status "Test Automation")" != "PASSED" ]
  _either_has "skipped.bats"
  _either_has "skipped"
}

# ===================================================================
# report mode not called by phase2
# ===================================================================

@test "phase2: per-file report appears in output" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _phase2_run tests/good.bats tests/skipped.bats
  # the output/report must contain per-file execution section.
  local combined
  combined="$output$stderr"
  case "$combined" in
    *"Per-file execution"*) ;; # OK
    *) printf 'expected "Per-file execution" in output\nstdout: %s\nstderr: %s\n' "$output" "$stderr" >&2; return 1 ;;
  esac
}

# ===================================================================
# --verify only checks digest for ci-bats-file
# ===================================================================

@test "verify re-reads CI for ci-bats-file, detects changed count" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..1\nok 1 good')"
  # Record the entry.
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Now change the stub so the log has 2 tests instead of 1.
  _mac_setup_success "plugins/gaia/tests/good.bats" "$(printf '1..2\nok 1 good\nok 2 extra')"
  # --verify reads the CI platform again and sees that the count changed.
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  # Should exit 1 (MISMATCH) because the log now has different counts.
  [ "$status" -ne 0 ]
  _either_has "MISMATCH"
}

# ===================================================================
# format_problem accepts entries missing required fields
# ===================================================================

@test "ci-bats-file entry without run_conclusion refused by format check" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  # Manually write a ci-bats-file entry missing run_conclusion and job_conclusion.
  local record="$STORY_DIR/ac-evidence.json"
  mkdir -p "$STORY_DIR"
  local digest
  local entry_json='{"id":"ev-1","ac":"AC1","kind":"ci-bats-file","platform":"github","repository":"acme/widgets","run_id":5000,"attempt":1,"job":"macos-bash32-suites","file":"plugins/gaia/tests/good.bats","run_head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","pass_count":1,"fail_count":0,"skip_count":0,"recorded_at":"2026-12-28T00:00:00Z"}'
  digest="$(printf '%s' "$entry_json" | jq -c 'del(.digest)' | tr -d '\n' | shasum -a 256 | cut -d' ' -f1)"
  entry_json="$(printf '%s' "$entry_json" | jq -c --arg d "$digest" '. + {digest: $d}')"
  printf '{"schema_version":1,"entries":[%s]}\n' "$entry_json" > "$record"
  # format_problem should refuse this entry (no run_conclusion, no job_conclusion,
  # no runner label). The format check catches the missing field before
  # --check-record even runs.
  run --separate-stderr bash "$RECORDER" --check-record --file "plugins/gaia/tests/good.bats" \
    --commit "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" --story-file "$STORY"
  [ "$status" -ne 0 ]
  _err_has "run_conclusion"
}

# ===================================================================
# multiple plan lines or no plan line
# ===================================================================

@test "macOS CI: two plan lines in section, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  # Two identical plan lines: a section holds exactly one.
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "plugins/gaia/tests/good.bats" "$(printf '1..2\n1..2\nok 1 good\nok 2 extra')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  # Both plans have the same count, so only the duplicate is wrong.
  [ "$status" -ne 0 ]
  _err_has "plan"
  _nothing_recorded
}

@test "macOS CI: no plan line in section, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  # Log with NO plan line in the section — just result lines.
  _make_job_log "$GH_STUB_DIR/logs" "macOS" \
    "plugins/gaia/tests/good.bats" "$(printf 'ok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  # no plan line. plan_total=0, result_count=1. 1 != 0 → "plan" error.
  # This particular case may already fail. The defect is about the general
  # rule that "more than one or none must be refused with plan".
  [ "$status" -ne 0 ]
  _err_has "plan"
  _nothing_recorded
}

# ===================================================================
# Operating System group match too loose
# ===================================================================

@test "macOS CI: OS group says 'not macOS', not matched as macOS" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local pr_head
  pr_head="$(_mac_pr_head)"
  _mac_stub_run "success" "$pr_head"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:macos-14-arm64"
  _mac_stub_pr true "$pr_head" "$HEAD_SHA"
  # Operating System group says "not macOS" — a line containing "macOS" as
  # a substring, but not an exact "macOS" line.
  local ts="2026-12-27T20:54:03.0000000Z"
  {
    printf '\xEF\xBB\xBF'
    printf '%s \033[36;1m##[group]Operating System\033[0m\n' "$ts"
    printf '%s not macOS but something else\n' "$ts"
    printf '%s ##[endgroup]\n' "$ts"
    printf '%s ##[group]plugins/gaia/tests/good.bats\n' "$ts"
    printf '%s 1..1\n' "$ts"
    printf '%s ok 1 good\n' "$ts"
    printf '%s ##[endgroup]\n' "$ts"
  } > "$GH_STUB_DIR/logs"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "plugins/gaia/tests/good.bats" --repository "$GH_STUB_REPO"
  # Only the exact line "macOS" counts, not a longer text that holds it.
  [ "$status" -ne 0 ]
  _err_has "macOS"
  _nothing_recorded
}

# ===================================================================
# jq present but listing fails (commit does not resolve), gate refuses
# ===================================================================

@test "jq present but listing fails on bad commit, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local bad_sha
  bad_sha="$(printf '%040d' 7)"
  _snapshot_story
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$bad_sha" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "could not be determined"
  _err_has "does not resolve in the code tree"
}

# ===================================================================
# no jq and no runner file, gate refuses
# ===================================================================

@test "no jq and runner file missing, gate refuses" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  local shim
  shim="$(_nojq_shim)"
  local copy_root="$TEST_TMP/plugin-copy2"
  cp -r "$PLUGIN" "$copy_root"
  rm -f "$copy_root/scripts/review-common/qa-test-runner.sh"
  _snapshot_story
  run --separate-stderr env PATH="$shim" PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$copy_root/scripts/review-gate.sh" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$ev"
  [ "$status" -ne 0 ]
  _assert_unchanged "QA Tests"
  _assert_story_unchanged
  _err_has "qa-test-runner.sh) is not installed"
}

# ===================================================================
# no jq and only deleted bats listed, gate accepts
# ===================================================================

@test "no jq and only deleted bats listed, gate accepts" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "gone" "  true"
  _commit base
  git -C "$TREE" rm -q "tests/gone.bats"
  _commit "delete gone"
  _story tests/gone.bats
  _config
  local ev="$TEST_TMP/evidence.json"
  printf '{"suites":[{"name":"tier_1","command":"bats tests/","exit_code":0,"duration_seconds":1,"pass_count":1,"fail_count":0,"required":true}],"tier":"tier_1","context":"local","wall_clock_seconds":1,"head_sha":"%s"}\n' "$HEAD_SHA" > "$ev"
  local shim
  shim="$(_nojq_shim)"
  run --separate-stderr env PATH="$shim" PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$HEAD_SHA" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$ev"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# gate accepts evidence from a linked worktree at the same commit
# ===================================================================

@test "gate accepts evidence from a linked worktree at the same commit" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  git -C "$TREE" worktree add -q --detach "$TEST_TMP/wt" HEAD
  _story tests/good.bats
  _config
  local keep="$TREE"
  TREE="$TEST_TMP/wt"
  _run_qa
  TREE="$keep"
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
  git -C "$keep" worktree remove "$TEST_TMP/wt" 2>/dev/null || true
}

@test "gate accepts evidence from a second clone at the same commit" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  local clone2="$TEST_TMP/clone2"
  git clone -q "$TREE" "$clone2" 2>/dev/null
  _story tests/good.bats
  _config
  local keep="$TREE"
  TREE="$clone2"
  _run_qa
  TREE="$keep"
  [ "$status" -eq 0 ]
  _gate_update "QA Tests" "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# abbreviated and upper-case sha work for the gate check
# ===================================================================

@test "abbreviated sha resolves for the gate per-file check" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local short_sha
  short_sha="$(printf '%.7s' "$HEAD_SHA")"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$short_sha" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# phase2: planned file in prose not in File List, refused
# ===================================================================

@test "phase2: planned file in prose not in File List, refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "x"'
  _commit base
  _story tests/good.bats
  printf '\n## Notes\n\nsee tests/skipped.bats\n' >> "$STORY"
  _phase2_run tests/good.bats tests/skipped.bats
  [ "$(_row_status "Test Automation")" != "PASSED" ]
  _err_has "skipped.bats"
}

# ===================================================================
# phase2: no file ran, one of two planned has macOS record, refused
# ===================================================================

@test "phase2: two planned files all-skipped, only one macOS record, refused" {
  _make_project
  _bats_file "$TREE/tests" "skip_a" '  skip "no docker"'
  _bats_file "$TREE/tests" "skip_b" '  skip "no gpu"'
  _commit base
  _story tests/skip_a.bats tests/skip_b.bats
  _install_mac_gh_stub
  _mac_setup_success "tests/skip_a.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skip_a.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  _phase2_run tests/skip_a.bats tests/skip_b.bats
  [ "$(_row_status "Test Automation")" != "PASSED" ]
  _either_has "skip_b.bats"
}

# ===================================================================
# verify compares each recorded field for ci-bats-file
# ===================================================================

@test "verify detects changed runner label" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Change the job labels so the runner label differs.
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:ubuntu-latest"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "MISMATCH"
  _either_has "label"
}

@test "verify detects changed job conclusion" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Change the job conclusion.
  _mac_stub_jobs "macos-bash32-suites:failure:$MAC_JOB_ID:macos-14-arm64"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "MISMATCH"
  _either_has "job_conclusion"
}

@test "verify detects changed pass count" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Change the log to have 2 passing tests instead of 1.
  _make_job_log "$GH_STUB_DIR/logs" "macOS" "tests/good.bats" "$(printf '1..2\nok 1 good\nok 2 extra')"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "MISMATCH"
  _either_has "pass_count"
}

@test "verify detects changed pull request merge commit" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Change the PR merge commit.
  local pr_head
  pr_head="$(_mac_pr_head)"
  local other_merge
  other_merge="$(printf '%040d' 999)"
  _mac_stub_pr true "$pr_head" "$other_merge"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "MISMATCH"
  _either_has "pr_merge_commit_sha"
}

@test "verify detects job gone from CI as CANNOT BE READ" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Rename the job so it is no longer found.
  _mac_stub_jobs "other-job:success:$MAC_JOB_ID:macos-14-arm64"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "CANNOT BE READ"
}

@test "verify with escape-sequence gh re-reads log successfully" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  export GH_STUB_LOG_MODE="escape"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -eq 0 ]
  _either_has "match"
}

# ===================================================================
# verify detects changed run conclusion
# ===================================================================

@test "verify detects changed run conclusion" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Change the run conclusion from success to failure.
  _mac_stub_run "failure" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "MISMATCH"
  _either_has "run_conclusion"
}

# ===================================================================
# verify handles two labels without false MISMATCH
# ===================================================================

@test "verify matches macos label when runner has two labels" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  # Set up with two labels: self-hosted AND macos-14-arm64.
  _mac_stub_run "success" "$HEAD_SHA"
  _mac_stub_jobs "macos-bash32-suites:success:$MAC_JOB_ID:self-hosted,macos-14-arm64"
  _make_job_log "$GH_STUB_DIR/logs" "macOS" "tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Verify with the same two labels must say "match", not MISMATCH.
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -eq 0 ]
  _either_has "match"
}

# ===================================================================
# verify detects section gone from job log
# ===================================================================

@test "verify detects section gone from job log as CANNOT BE READ" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Replace the log with one that has no section for the file.
  _make_job_log "$GH_STUB_DIR/logs" "macOS" "tests/other.bats" "$(printf '1..1\nok 1 other')"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "CANNOT BE READ"
}

@test "verify detects OS group changed to Linux as CANNOT BE READ" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  # Replace the log with one whose OS group says Linux.
  _make_job_log "$GH_STUB_DIR/logs" "Linux" "tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -ne 0 ]
  _either_has "CANNOT BE READ"
}

@test "recording without pull request refuses when run id differs" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_no_pr "tests/good.bats" "$(printf '1..1\nok 1 good')" "$HEAD_SHA"
  # Overwrite the run stub so the JSON has a different run id.
  local stub_key
  stub_key="$(_stub_key "repos/$GH_STUB_REPO/actions/runs/$MAC_RUN_ID/attempts/1")"
  jq '.id = 9999' "$GH_STUB_DIR/$stub_key" > "$GH_STUB_DIR/$stub_key.tmp" \
    && mv "$GH_STUB_DIR/$stub_key.tmp" "$GH_STUB_DIR/$stub_key"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 2 ]
  _either_has "another run or attempt"
  _nothing_recorded
}

# ===================================================================
# --file and --job input validation
# ===================================================================

@test "recorder refuses --file with control characters" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  local bad_file
  bad_file="$(printf 'tests/go\tod.bats')"
  _mac_setup_success "$bad_file" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "$bad_file" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _nothing_recorded
  _err_has "has no valid file"
}

@test "recorder refuses --file with dot-dot segments" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "tests/../tests/good.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/../tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _nothing_recorded
  _err_has "has no valid file"
}

@test "recorder refuses --job with control characters" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _install_mac_gh_stub
  _mac_setup_success "tests/good.bats" "$(printf '1..1\nok 1 good')"
  local bad_job
  bad_job="$(printf 'macos\nbash32')"
  # The run holds a job of that very name, so only the check refuses it.
  local jobs="$GH_STUB_DIR/$(_stub_key "repos/$GH_STUB_REPO/actions/runs/$MAC_RUN_ID/attempts/1/jobs?per_page=100&page=1")"
  jq --arg n "$bad_job" '.jobs[0].name = $n' "$jobs" > "$jobs.new"
  mv "$jobs.new" "$jobs"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "$bad_job" \
    --file "tests/good.bats" --repository "$GH_STUB_REPO"
  [ "$status" -ne 0 ]
  _nothing_recorded
  _err_has "has no valid job"
}

# ===================================================================
# report macOS lines via check-record
# ===================================================================

@test "report lists macOS counts via check-record for unexecuted file" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY" --commit "$HEAD_SHA"
  [ "$status" -eq 0 ]
  _out_has "macOS"
  _out_has "skipped.bats"
}

# ===================================================================
# gate from inside the repo without --repo and --sha
# ===================================================================

@test "gate from inside repo without --repo: ran file accepted, skipped refused" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  # Call the gate from INSIDE the repository, without --repo, --sha, or
  # PROJECT_PATH. The gate must resolve the repository from the cwd.
  run --separate-stderr env -u PROJECT_PATH PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash -c "cd '$TREE' && '$GATE' update --story '$KEY' --gate 'QA Tests' --verdict PASSED --report '$REPORT' --execution-evidence '$ev'"
  [ "$status" -ne 0 ]
  _err_has "skipped.bats"
  _err_lacks "/tests/skipped.bats:"
}

@test "gate from inside repo without --repo: only ran files, accepted" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  run --separate-stderr env -u PROJECT_PATH PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash -c "cd '$TREE' && '$GATE' update --story '$KEY' --gate 'QA Tests' --verdict PASSED --report '$REPORT' --execution-evidence '$ev'"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# ===================================================================
# report macOS lines without head_sha
# ===================================================================

@test "report without head_sha does not list records for every commit" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  local ev_no_sha="$TEST_TMP/evidence-no-sha.json"
  jq 'del(.head_sha)' "$ev" > "$ev_no_sha"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev_no_sha" --story-file "$STORY"
  [ "$status" -eq 0 ]
  _out_lacks "macOS run"
  _out_has "no commit"
}

# ===================================================================
# abbreviated SHA resolves for macOS record check
# ===================================================================

@test "abbreviated sha resolves for macOS record in gate check" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  local short_sha
  short_sha="$(printf '%.7s' "$HEAD_SHA")"
  # An abbreviated SHA must still match the macOS record (resolved to full).
  # Pass --sha with the abbreviated value directly.
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$short_sha" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

@test "upper-case sha resolves for macOS record in gate check" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  local upper_sha
  upper_sha="$(printf '%s' "$HEAD_SHA" | tr 'a-f' 'A-F')"
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha "$upper_sha" --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -eq 0 ]
  [ "$(_row_status "QA Tests")" = "PASSED" ]
}

# ===================================================================
# phase2 code_tree with special characters
# ===================================================================

@test "phase2 code_tree with double-quote in path produces valid JSON" {
  _make_project
  local special_tree="$TEST_TMP/tree-with\"dq"
  mkdir -p "$special_tree"
  cp -a "$TREE/." "$special_tree/"
  git -C "$special_tree" config user.email fixture@example.invalid
  git -C "$special_tree" config user.name fixture
  git -C "$special_tree" config commit.gpgsign false
  TREE="$special_tree"
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _phase2_run tests/good.bats
  [ "$status" -eq 0 ]
  local ev_file
  ev_file="$(find "$ROOT/.gaia/artifacts/test-artifacts/test-results" -name '*-execution.json' | head -1)"
  [ -n "$ev_file" ]
  jq -e '.code_tree' "$ev_file" >/dev/null 2>&1
  local actual_tree
  actual_tree="$(jq -r '.code_tree' "$ev_file")"
  local expected_tree
  expected_tree="$(cd "$TREE" && pwd -P)"
  [ "$actual_tree" = "$expected_tree" ]
}

# ===================================================================
# no commit to match a macOS record with
# ===================================================================

@test "sha none refuses skipped file even with macOS record" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _bats_file "$TREE/tests" "skipped" '  skip "no docker"'
  _commit base
  _story tests/good.bats tests/skipped.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  _install_mac_gh_stub
  _mac_setup_success "tests/skipped.bats" "$(printf '1..1\nok 1 good')"
  run --separate-stderr bash "$RECORDER" --story-file "$STORY" --ac AC1 \
    --kind ci-bats-file --platform github --pull-request "$MAC_PR_NO" \
    --run-id "$MAC_RUN_ID" --attempt 1 --job "macos-bash32-suites" \
    --file "tests/skipped.bats" --repository "$GH_STUB_REPO"
  [ "$status" -eq 0 ]
  run --separate-stderr env PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" \
    bash "$GATE" update --story "$KEY" --gate "QA Tests" --verdict PASSED \
    --sha none --repo "$TREE" --report "$REPORT" \
    --execution-evidence "$(_qa_evidence)"
  [ "$status" -ne 0 ]
  _err_has "skipped.bats"
}

@test "report shows error when evidence has bad pass_count type" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  # Create evidence with pass_count as an object instead of a number.
  local bad_ev="$TEST_TMP/bad-type-evidence.json"
  jq '.suites[0].files[0].pass_count = {"broken": true}' "$(_qa_evidence)" > "$bad_ev"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$bad_ev" --story-file "$STORY"
  [ "$status" -eq 0 ]
  _out_has "error"
}

@test "report shows error when test-ac-map is broken JSON" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  _run_qa
  [ "$status" -eq 0 ]
  local ev="$(_qa_evidence)"
  mkdir -p "$STORY_DIR"
  printf 'NOT VALID JSON\n' > "$STORY_DIR/test-ac-map.json"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$ev" --story-file "$STORY"
  _out_has "error"
  [ "$status" -eq 0 ]
}

@test "report shows error in output when jq cannot read evidence" {
  _make_project
  _bats_file "$TREE/tests" "good" "  true"
  _commit base
  _story tests/good.bats
  _config
  local bad_ev="$TEST_TMP/bad-evidence.json"
  printf 'this is not json\n' > "$bad_ev"
  run --separate-stderr bash "$RUNNER" --format-per-file-report \
    --evidence "$bad_ev" --story-file "$STORY"
  _out_has "error"
  [ "$status" -eq 0 ]
}
