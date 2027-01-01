#!/usr/bin/env bats
# ac-coverage-evidence.bats — acceptance criteria verified by recorded evidence.
#
# A criterion checked by a reproduction record or by a CI job run has no test
# to map. record-ac-evidence.sh records such evidence in ac-evidence.json next
# to story.md; a test-to-AC map entry that names an evidence entry counts for
# its criterion only when the record is in the script's format, still holds,
# is bound to the commit under review and the criterion names that kind of
# check. The CI platform is a stub: no test needs the network.

load 'test_helper.bash'

setup() {
  common_setup
  KEY="E$((900))-S$((79))"
  ANALYZER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/ac-coverage-analyzer.sh"
  COLLECTOR="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  RECORDER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/record-ac-evidence.sh"
  RESOLVER="$SCRIPTS_DIR/verdict-resolver.sh"
  # A missing script fails every test; nothing is skipped.
  [ -x "$ANALYZER" ] || { echo "missing script under test: $ANALYZER" >&2; return 1; }
  [ -x "$RECORDER" ] || { echo "missing script under test: $RECORDER" >&2; return 1; }

  ROOT="$TEST_TMP/project"
  FOLDER="$ROOT/artifacts/my-story"
  STORY="$FOLDER/story.md"
  MAP="$FOLDER/test-ac-map.json"
  RECORD="$FOLDER/ac-evidence.json"
  REPO="$TEST_TMP/repo"
  OUT="$TEST_TMP/out"
  CHECK="$TEST_TMP/check.json"
  mkdir -p "$ROOT/.gaia" "$FOLDER/evidence" "$OUT"
  unset PROJECT_CONFIG PROJECT_PATH
  export PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT"
  printf '{"findings":[]}\n' > "$TEST_TMP/llm.json"
  write_story
  printf 'before the change: refused\n' > "$FOLDER/evidence/repro.txt"
  build_repo
  install_gh_stub
}
teardown() { common_teardown; }

# --- helpers ---

write_story() {
  cat > "$STORY" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [ ] **AC1:** (reproduce first) Given the old code, when the script runs, then the refusal is recorded in the story as a reproduction record.
- [ ] **AC2:** Given the new tests, when they run on bash 5 and in the macOS job of CI, then they pass.
- [ ] **AC3:** Given a valid login, when the user signs in, then the dashboard is shown.
STORY
}

g() { git -C "$REPO" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

# A reviewed tree whose HEAD is the merged commit. AC3 has a keyed test.
build_repo() {
  git init -q "$REPO"
  mkdir -p "$REPO/tests"
  printf '@%s "%s AC3 shows the dashboard" { true; }\n' "test" "$KEY" > "$REPO/tests/login.bats"
  g add -A
  g commit -q -m merged
  MERGED="$(g rev-parse HEAD)"
  PR_HEAD="$(printf 'b%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40)"
}

# The stub answers `gh api <path>` from files in GH_STUB_DIR and
# `gh repo view` with GH_STUB_REPO; an unknown path is a 404.
install_gh_stub() {
  mkdir -p "$TEST_TMP/bin" "$TEST_TMP/gh"
  cat > "$TEST_TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "repo" ]; then printf '%s\n' "$GH_STUB_REPO"; exit 0; fi
[ "$1" = "api" ] || exit 64
key="$(printf '%s' "$2" | tr '/?&=' '____')"
[ -f "$GH_STUB_DIR/$key" ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
cat "$GH_STUB_DIR/$key"
STUB
  chmod +x "$TEST_TMP/bin/gh"
  export GH_STUB_DIR="$TEST_TMP/gh" GH_STUB_REPO="acme/widgets"
  export PATH="$TEST_TMP/bin:$PATH"
  RUN_ID="$((4000 + 17))"
  PR_NO="$((30 + 4))"
  stub_run success completed "$PR_HEAD"
  stub_jobs "macos-bash32:success" "lint:success"
  stub_pr true "$PR_HEAD" "$MERGED"
}

stub_file() { printf '%s' "$1" | tr '/?&=' '____'; }

# stub_run <conclusion> <status> <head sha> [attempt]
stub_run() {
  local attempt="${4:-1}"
  jq -n --argjson id "$RUN_ID" --argjson a "$attempt" --arg c "$1" --arg s "$2" --arg h "$3" \
    '{id: $id, run_attempt: $a, status: $s, conclusion: $c, head_sha: $h}' \
    > "$GH_STUB_DIR/$(stub_file "repos/acme/widgets/actions/runs/$RUN_ID/attempts/$attempt")"
}

# stub_jobs <name:conclusion>... — the jobs of attempt 1.
stub_jobs() {
  local spec list='[]'
  for spec in "$@"; do
    list="$(printf '%s' "$list" | jq -c --arg n "${spec%%:*}" --arg c "${spec#*:}" '. + [{name: $n, conclusion: $c}]')"
  done
  printf '%s' "$list" | jq '{total_count: length, jobs: .}' \
    > "$GH_STUB_DIR/$(stub_file "repos/acme/widgets/actions/runs/$RUN_ID/attempts/1/jobs?per_page=100&page=1")"
}

# stub_pr <merged> <head sha> <merge commit sha>
stub_pr() {
  jq -n --argjson n "$PR_NO" --argjson m "$1" --arg h "$2" --arg mc "$3" \
    '{number: $n, merged: $m, head: {sha: $h}, merge_commit_sha: $mc}' \
    > "$GH_STUB_DIR/$(stub_file "repos/acme/widgets/pulls/$PR_NO")"
}

record_repro() {
  "$RECORDER" --story-file "$STORY" --ac AC1 --kind reproduction \
    --file artifacts/my-story/evidence/repro.txt --command "bash repro.sh" --exit-code 1
}

record_ci() {
  "$RECORDER" --story-file "$STORY" --ac AC2 --kind ci-run --platform github \
    --pull-request "$PR_NO" --run-id "$RUN_ID" --attempt 1 --job macos-bash32
}

write_map() { printf '%s\n' "$1" > "$MAP"; }

evidence_map() {
  write_map '{"entries": [{"ac": "AC1", "evidence": "ev-1"}, {"ac": "AC2", "evidence": "ev-2"}]}'
}

# The analyzer's JSON is on stdout only. Its stderr carries notes, such as the
# one printed where no timeout command exists (stock macOS), and must stay out
# of the JSON that the checks below read.
analyze() {
  status=0
  "$ANALYZER" --story-file "$STORY" --story-key "$KEY" --test-dir "$REPO" --stack bash-dev \
    > "$CHECK" 2> "$CHECK.err" || status=$?
  output=$(cat "$CHECK")
  diag=$(cat "$CHECK.err")
}

ac_status() { jq -r --arg id "$1" '.ac_results[] | select(.ac_id == $id) | .status' "$CHECK"; }

map_findings() { jq -r '.findings[] | select(.rule == "ac-coverage-map") | .message' "$CHECK"; }

verdict() {
  (cd "$REPO" && "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" --output-dir "$OUT" \
    --test-dir "$REPO" --stack bash-dev > /dev/null 2>&1)
  "$RESOLVER" --skill gaia-qa-tests --analysis-results "$OUT/analysis-results.json" \
    --llm-findings "$TEST_TMP/llm.json" 2>/dev/null
}

# --- recorder: reproduction ---

@test "record: a reproduction is written with the file hash, command and exit code (AC2)" {
  run record_repro
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "ev-1" ]
  run jq -r '.entries[0] | [.id, .ac, .kind, .file, .command, (.exit_code | tostring)] | join("|")' "$RECORD"
  [ "$output" = "ev-1|AC1|reproduction|artifacts/my-story/evidence/repro.txt|bash repro.sh|1" ]
  want="$("$RECORDER" --sha256-of "$FOLDER/evidence/repro.txt")"
  [ "$(jq -r '.entries[0].sha256' "$RECORD")" = "$want" ]
  [ "${#want}" -eq 64 ]
  run "$RECORDER" --check-format "$RECORD"
  [ "$status" -eq 0 ]
}

@test "record: a later entry is appended with the next id (AC2)" {
  record_repro > /dev/null
  run "$RECORDER" --story-file "$STORY" --ac AC1 --kind reproduction \
    --file "$FOLDER/evidence/repro.txt" --command "bash again.sh" --exit-code 0
  [ "$status" -eq 0 ]
  [ "$(jq -r '[.entries[].id] | join(",")' "$RECORD")" = "ev-1,ev-2" ]
  [ "$(jq -r '.entries[1].file' "$RECORD")" = "artifacts/my-story/evidence/repro.txt" ]
}

@test "record: a reproduction that cannot be proved is refused and nothing is written (AC2)" {
  outside="$TEST_TMP/outside.txt"
  printf 'x\n' > "$outside"
  ln -s "$FOLDER/evidence/repro.txt" "$FOLDER/evidence/link.txt"
  for args in \
    "--file artifacts/my-story/evidence/none.txt --command c --exit-code 1|does not exist" \
    "--file $outside --command c --exit-code 1|not under the project" \
    "--file artifacts/my-story/evidence/link.txt --command c --exit-code 1|symbolic link" \
    "--file artifacts/my-story/evidence/repro.txt --command c --exit-code 300|0 to 255" \
    "--file artifacts/my-story/evidence/repro.txt --exit-code 1|--command"; do
    # shellcheck disable=SC2086
    run "$RECORDER" --story-file "$STORY" --ac AC1 --kind reproduction ${args%%|*}
    [ "$status" -eq 2 ]
    [[ "$output" == *"${args#*|}"* ]] || false
    [ ! -e "$RECORD" ]
  done
  run "$RECORDER" --story-file "$STORY" --ac AC9 --kind reproduction \
    --file artifacts/my-story/evidence/repro.txt --command c --exit-code 1
  [ "$status" -eq 2 ]
  [[ "$output" == *"no criterion AC9"* ]] || false
  [ ! -e "$RECORD" ]
}

@test "record: a file in another format is left as it is (AC2)" {
  printf '{"entries": []}\n' > "$RECORD"
  run record_repro
  [ "$status" -eq 2 ]
  [[ "$output" == *"no schema_version 1"* ]] || false
  [ "$(cat "$RECORD")" = '{"entries": []}' ]
}

# --- recorder: CI run ---

@test "record: a CI run is written with the values read from the platform (AC2)" {
  run record_ci
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "ev-1" ]
  run jq -r '.entries[0] | [.kind, .platform, .repository, (.pull_request | tostring), (.run_id | tostring),
    (.attempt | tostring), .job, .run_conclusion, .run_head_sha, .job_conclusion, (.pr_merged | tostring),
    .pr_head_sha, .pr_merge_commit_sha] | join("|")' "$RECORD"
  [ "$output" = "ci-run|github|acme/widgets|$PR_NO|$RUN_ID|1|macos-bash32|success|$PR_HEAD|success|true|$PR_HEAD|$MERGED" ]
}

@test "record: a CI run that cannot be proved is refused and nothing is written (AC2)" {
  check_refused() {
    run record_ci
    [ "$status" -eq 2 ]
    [[ "$output" == *"$1"* ]] || false
    [[ "$output" == *"nothing is recorded"* ]] || false
    [ ! -e "$RECORD" ]
  }
  stub_run failure completed "$PR_HEAD"
  check_refused "conclusion failure, not success"
  stub_run success completed "$PR_HEAD"
  stub_jobs "lint:success"
  check_refused 'no job named "macos-bash32"'
  stub_jobs "macos-bash32:skipped"
  check_refused 'conclusion skipped, not success'
  stub_jobs "macos-bash32:cancelled"
  check_refused 'conclusion cancelled, not success'
  stub_jobs "macos-bash32:success"
  stub_pr false "$PR_HEAD" "$MERGED"
  check_refused "is not merged"
  stub_pr true "$MERGED" "$MERGED"
  check_refused "is not the final head commit"
  rm "$GH_STUB_DIR/$(stub_file "repos/acme/widgets/pulls/$PR_NO")"
  check_refused "pull request $PR_NO cannot be read"
  rm "$GH_STUB_DIR/$(stub_file "repos/acme/widgets/actions/runs/$RUN_ID/attempts/1")"
  check_refused "attempt 1 cannot be read"
}

@test "record: an unsupported platform or a bad number is refused before anything is read (AC2)" {
  run "$RECORDER" --story-file "$STORY" --ac AC2 --kind ci-run --platform gitlab \
    --pull-request 1 --run-id 2 --attempt 1 --job j
  [ "$status" -eq 2 ]
  [[ "$output" == *"only github is supported"* ]] || false
  run "$RECORDER" --story-file "$STORY" --ac AC2 --kind ci-run --platform github \
    --pull-request 01 --run-id 2 --attempt 1 --job j
  [ "$status" -eq 2 ]
  [[ "$output" == *"--pull-request must be a whole number"* ]] || false
  [ ! -e "$RECORD" ]
}

# --- analyzer ---

@test "analyzer: recorded evidence covers the criteria it names, listed with source evidence (AC3)" {
  record_repro > /dev/null
  record_ci > /dev/null
  evidence_map
  analyze
  [ "$status" -eq 0 ]
  [ "$(ac_status AC1)" = "MET" ]
  [ "$(ac_status AC2)" = "MET" ]
  [ "$(ac_status AC3)" = "MET" ]
  [ "$(jq -r '.status' "$CHECK")" = "passed" ]
  run jq -r '.ac_results[] | select(.ac_id == "AC1") | .evidence[0] | [.source, .evidence, .kind, .file] | join("|")' "$CHECK"
  [ "$output" = "evidence|ev-1|reproduction|artifacts/my-story/evidence/repro.txt" ]
  run jq -r '.ac_results[] | select(.ac_id == "AC2") | .evidence[0] | [.source, .kind, .pr_merge_commit_sha] | join("|")' "$CHECK"
  [ "$output" = "evidence|ci-run|$MERGED" ]
  [ "$(jq '[.ac_results[] | select(.ac_id == "AC3") | has("evidence")] | .[0]' "$CHECK")" = "false" ]
  [ "$(verdict)" = "APPROVE" ]
}

@test "analyzer: a CI run counts only in a review of the merged commit (AC3)" {
  record_ci > /dev/null
  write_map '{"entries": [{"ac": "AC2", "evidence": "ev-1"}]}'
  g commit -q --allow-empty -m "worktree commit"
  analyze
  [ "$status" -eq 0 ]
  [ "$(ac_status AC2)" = "NOT MET" ]
  [[ "$(map_findings)" == *"merge commit $MERGED of pull request $PR_NO is not the commit under review"* ]] || false
  [ "$(jq '[.findings[] | select(.rule == "ac-coverage-map") | .blocking] | all' "$CHECK")" = "true" ]
}

@test "analyzer: a changed reproduction file covers nothing (AC3)" {
  record_repro > /dev/null
  write_map '{"entries": [{"ac": "AC1", "evidence": "ev-1"}]}'
  printf 'edited later\n' >> "$FOLDER/evidence/repro.txt"
  analyze
  [ "$(ac_status AC1)" = "NOT MET" ]
  [[ "$(map_findings)" == *"no longer has the recorded sha256"* ]] || false
  rm "$FOLDER/evidence/repro.txt"
  analyze
  [[ "$(map_findings)" == *"cannot be read"* ]] || false
}

@test "analyzer: evidence of a kind the criterion does not name covers nothing (AC3)" {
  record_repro > /dev/null
  record_ci > /dev/null
  # AC3 names neither a reproduction record nor a CI run; the entries were
  # recorded for AC1 and AC2, so they are refused for AC3 as well.
  write_map '{"entries": [{"ac": "AC3", "evidence": "ev-1"}, {"ac": "AC1", "evidence": "ev-2"}]}'
  analyze
  [[ "$(map_findings)" == *"evidence ev-1: the evidence entry ev-1 was recorded for AC1, not for AC3"* ]] || false
  [[ "$(map_findings)" == *"evidence ev-2: the evidence entry ev-2 was recorded for AC2, not for AC1"* ]] || false
  sed -e 's/(reproduce first) //' -e 's/is recorded in the story as a reproduction record/is shown/' \
    "$STORY" > "$STORY.new" && mv "$STORY.new" "$STORY"
  write_map '{"entries": [{"ac": "AC1", "evidence": "ev-1"}]}'
  analyze
  [ "$(ac_status AC1)" = "NOT MET" ]
  [[ "$(map_findings)" == *"does not name a reproduction record"* ]] || false
}

@test "analyzer: a missing record, entry or criterion covers nothing (AC3)" {
  write_map '{"entries": [{"ac": "AC1", "evidence": "ev-1"}]}'
  analyze
  [[ "$(map_findings)" == *"ac-evidence.json is missing: record the evidence with record-ac-evidence.sh"* ]] || false
  record_repro > /dev/null
  write_map '{"entries": [{"ac": "AC1", "evidence": "ev-7"}, {"ac": "AC8", "evidence": "ev-1"}]}'
  analyze
  [[ "$(map_findings)" == *"has no entry ev-7"* ]] || false
  [[ "$(map_findings)" == *"AC AC8, evidence ev-1: the story has no such AC"* ]] || false
  [ "$(jq -r '.status' "$CHECK")" = "failed" ]
}

@test "analyzer: a map entry that names evidence and a test is a broken map (AC3)" {
  write_map '{"entries": [{"ac": "AC1", "evidence": "ev-1", "file": "tests/login.bats", "test": "x"}]}'
  analyze
  [ "$status" -eq 1 ]
  [[ "$diag" == *"names evidence and a file, test or ref"* ]] || false
  write_map '{"entries": [{"ac": "AC1", "evidence": ""}]}'
  analyze
  [ "$status" -eq 1 ]
  [[ "$diag" == *"entry 1 has no evidence"* ]] || false
}

@test "analyzer: without a test or accepted evidence a criterion stays not met as before (AC5)" {
  analyze
  [ "$status" -eq 0 ]
  [ "$(ac_status AC1)" = "NOT MET" ]
  [ "$(ac_status AC2)" = "NOT MET" ]
  [ "$(jq -r '.findings[] | select(.rule == "ac-coverage-AC1") | "\(.blocking) \(.message)"' "$CHECK")" \
    = "true Primary AC AC1 is NOT MET: 0 matching tests" ]
  [ "$(jq '[.ac_results[] | has("evidence")] | any' "$CHECK")" = "false" ]
  [ "$(verdict)" = "REQUEST_CHANGES" ]
}

@test "analyzer: a hand-written evidence file is never counted (AC5)" {
  evidence_map
  # Plausible values, but not written by the recorder: no digest.
  jq -n --arg h "$("$RECORDER" --sha256-of "$FOLDER/evidence/repro.txt")" \
    '{schema_version: 1, entries: [{id: "ev-1", ac: "AC1", kind: "reproduction",
      file: "artifacts/my-story/evidence/repro.txt", sha256: $h, command: "c", exit_code: 1,
      recorded_at: "2026-01-01T00:00:00Z"}]}' > "$RECORD"
  analyze
  [ "$(ac_status AC1)" = "NOT MET" ]
  [[ "$(map_findings)" == *"has no valid digest"* ]] || false
  # A recorded entry edited by hand no longer matches its digest.
  rm "$RECORD"
  record_repro > /dev/null
  record_ci > /dev/null
  jq '.entries[1].pr_merge_commit_sha = "'"$PR_HEAD"'"' "$RECORD" > "$RECORD.new" && mv "$RECORD.new" "$RECORD"
  analyze
  [ "$(ac_status AC1)" = "NOT MET" ]
  [ "$(ac_status AC2)" = "NOT MET" ]
  [[ "$(map_findings)" == *"entry 2 has a digest that does not match its values"* ]] || false
  [ "$(verdict)" = "REQUEST_CHANGES" ]
}

# --- verify (the reviewer's re-read) ---

@test "verify: each entry is read again and the recorded and current values are printed (AC4)" {
  record_repro > /dev/null
  record_ci > /dev/null
  run "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == "entry ev-1 (reproduction, AC1): file artifacts/my-story/evidence/repro.txt, recorded sha256 "*", now "*": match" ]] || false
  [[ "${lines[1]}" == "entry ev-2 (ci-run, AC2): "*"pr_merge_commit_sha recorded $MERGED, now $MERGED: match" ]] || false
  [[ "${lines[1]}" == *"run_head_sha recorded $PR_HEAD, now $PR_HEAD"* ]] || false
  run "$RECORDER" --verify --story-file "$STORY" --entry ev-2
  [ "$status" -eq 0 ]
  [ "${#lines[@]}" -eq 1 ]
}

@test "verify: a changed hash or CI answer, or one that cannot be read, is a mismatch (AC4)" {
  record_repro > /dev/null
  record_ci > /dev/null
  printf 'changed\n' >> "$FOLDER/evidence/repro.txt"
  stub_pr true "$PR_HEAD" "$PR_HEAD"
  run "$RECORDER" --verify --story-file "$STORY"
  [ "$status" -eq 1 ]
  [[ "${lines[0]}" == *": MISMATCH" ]] || false
  [[ "${lines[1]}" == *"pr_merge_commit_sha recorded $MERGED, now $PR_HEAD: MISMATCH" ]] || false
  stub_jobs "macos-bash32:failure"
  run "$RECORDER" --verify --story-file "$STORY" --entry ev-2
  [ "$status" -eq 1 ]
  [[ "$output" == *"job_conclusion recorded success, now failure"* ]] || false
  rm "$GH_STUB_DIR/$(stub_file "repos/acme/widgets/pulls/$PR_NO")"
  run "$RECORDER" --verify --story-file "$STORY" --entry ev-2
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot be read"*": CANNOT BE READ" ]] || false
  run "$RECORDER" --verify --story-file "$STORY" --entry ev-9
  [ "$status" -eq 2 ]
}

# --- the recorder's functions, called by name ---

@test "functions: sha256_of, project_root_of, positive, story_has_ac and next_id" {
  # shellcheck source=/dev/null
  source "$RECORDER"
  [ "$(sha256_of "$FOLDER/evidence/repro.txt")" = "$("$RECORDER" --sha256-of "$FOLDER/evidence/repro.txt")" ]
  [ "$(project_root_of "$FOLDER")" = "$(cd "$ROOT" && pwd -P)" ]
  [ -z "$(project_root_of "$TEST_TMP")" ]
  positive 7
  run positive 0
  [ "$status" -ne 0 ]
  run positive 07
  [ "$status" -ne 0 ]
  run positive x
  [ "$status" -ne 0 ]
  story_has_ac "$STORY" AC2
  run story_has_ac "$STORY" AC
  [ "$status" -ne 0 ]
  [ "$(next_id "$RECORD")" = "ev-1" ]
  record_repro > /dev/null
  [ "$(next_id "$RECORD")" = "ev-2" ]
}

@test "functions: entry_digest and format_problem tie every value to the write" {
  # shellcheck source=/dev/null
  source "$RECORDER"
  record_repro > /dev/null
  entry="$(jq -c '.entries[0]' "$RECORD")"
  [ "$(entry_digest "$entry")" = "$(printf '%s' "$entry" | jq -r '.digest')" ]
  [ -z "$(format_problem "$RECORD")" ]
  jq '.entries[0].exit_code = 0' "$RECORD" > "$TEST_TMP/edited.json"
  [ "$(format_problem "$TEST_TMP/edited.json")" = "ac-evidence.json entry 1 has a digest that does not match its values" ]
  printf 'not json' > "$TEST_TMP/bad.json"
  [ "$(format_problem "$TEST_TMP/bad.json")" = "ac-evidence.json is not valid JSON" ]
}

@test "functions: gh_read, read_ci and ci_refusal read the platform through gh" {
  # shellcheck source=/dev/null
  source "$RECORDER"
  mkdir -p "$TEST_TMP/w"
  gh_read "repos/acme/widgets/pulls/$PR_NO" "$TEST_TMP/w/pr.json"
  [ "$(jq -r '.merge_commit_sha' "$TEST_TMP/w/pr.json")" = "$MERGED" ]
  run gh_read "repos/acme/widgets/pulls/1" "$TEST_TMP/w/none.json"
  [ "$status" -ne 0 ]
  [[ "$(cat "$TEST_TMP/w/none.json")" == *"HTTP 404"* ]] || false
  values="$(read_ci acme/widgets "$PR_NO" "$RUN_ID" 1 macos-bash32 "$TEST_TMP/w")"
  [ "$(printf '%s' "$values" | jq -r '.job_conclusion')" = "success" ]
  [ -z "$(ci_refusal "$values" macos-bash32 "$PR_NO")" ]
  [ "$(ci_refusal "$(printf '%s' "$values" | jq -c '.pr_merged = false')" macos-bash32 "$PR_NO")" \
    = "the pull request $PR_NO is not merged" ]
}

@test "functions: verify_entry, main and die keep their exit codes" {
  # shellcheck source=/dev/null
  source "$RECORDER"
  record_repro > /dev/null
  mkdir -p "$TEST_TMP/w"
  run verify_entry "$(jq -c '.entries[0]' "$RECORD")" "$(project_root_of "$FOLDER")" "$TEST_TMP/w"
  [ "$status" -eq 0 ]
  [[ "$output" == *": match" ]] || false
  run main --check-format "$RECORD"
  [ "$status" -eq 0 ]
  run die "stopped"
  [ "$status" -eq 2 ]
  [ "$output" = "record-ac-evidence.sh: stopped" ]
}

# --- published text and CI wiring ---

@test "the skill, the command page and the changelog describe the evidence entry (AC6)" {
  skill="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/SKILL.md"
  page="$BATS_TEST_DIRNAME/../../../documentation/commands/gaia-review-qa.html"
  changelog="$BATS_TEST_DIRNAME/../CHANGELOG.md"
  for f in "$skill" "$page"; do
    grep -q 'record-ac-evidence.sh' "$f"
    grep -q 'ac-evidence.json' "$f"
    grep -q '"evidence"' "$f"
    grep -qi 'never by hand' "$f"
    grep -q -- '--verify' "$f"
  done
  grep -q 'record-ac-evidence.sh' "$changelog"
}

@test "the test file runs in the macOS bash 3.2 job and has a shard (AC6)" {
  local check="$BATS_TEST_DIRNAME/../../../.github/scripts/check-macos-bash32-tests.sh"
  local shards="$BATS_TEST_DIRNAME/../../../.github/bats-shard-assignments.tsv"
  local fpath="plugins/gaia/tests/ac-coverage-evidence.bats"
  [ -x "$check" ] || { echo "checker not found"; return 1; }
  local printed
  printed="$(bash "$check" --print)" || { echo "--print failed"; return 1; }
  grep -qxF "$fpath" <<< "$printed" || { echo "$fpath not in --print output (whole line)"; return 1; }
  awk -F '\t' '$2 == "ac-coverage-evidence.bats" { found = 1 } END { exit !found }' "$shards"
}
