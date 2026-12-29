#!/usr/bin/env bats
# qa-tests-several-stacks.bats — the coverage analyzer and collector with
# several stacks: discovery per stack, deduplication, --print-stacks, and the
# SKILL.md invocation block.

load 'test_helper.bash'

setup() {
  common_setup
  KEY="E$((900))-S$((78))"
  ANALYZER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/ac-coverage-analyzer.sh"
  COLLECTOR="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  RECORDER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/record-guard-run.sh"
  RESOLVER="$SCRIPTS_DIR/verdict-resolver.sh"
  SKILL_MD="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/SKILL.md"
  [ -x "$ANALYZER" ] || { printf 'missing: %s\n' "$ANALYZER" >&2; return 1; }
  [ -x "$COLLECTOR" ] || { printf 'missing: %s\n' "$COLLECTOR" >&2; return 1; }
  [ -x "$RECORDER" ] || { printf 'missing: %s\n' "$RECORDER" >&2; return 1; }
  FOLDER="$TEST_TMP/artifacts/my-story"
  STORY="$FOLDER/story.md"
  MAP="$FOLDER/test-ac-map.json"
  REPO="$TEST_TMP/repo"
  GO_DIR="$REPO/services/api"
  TS_DIR="$REPO/web"
  OUT="$TEST_TMP/out"
  CHECK="$TEST_TMP/check.json"
  mkdir -p "$FOLDER" "$GO_DIR" "$TS_DIR" "$OUT"
  git init -q "$REPO"
  printf '{"findings":[]}\n' > "$TEST_TMP/llm.json"
  write_story_two_acs "$STORY"
  write_go_test add_test.go TestAddTwoNumbers
  write_ts_test label.test.ts "label shows the total"
}
teardown() { common_teardown; }

# --- helpers ---

write_story_two_acs() {
  cat > "$1" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given two numbers, when Add runs, then it returns their sum.
- [x] **AC2:** Given a total, when the label is shown, then it holds the number.
STORY
}

# story_with <File List text> — write a one-AC story with a File List section.
story_with() {
  local dest="$1"; shift
  cat > "$dest" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a thing, when it is used, then it works.

## File List

$(printf '%s\n' "$@")
STORY
}

write_go_test() {
  local file="$GO_DIR/$1" name="$2"
  cat > "$file" <<GO
package api

import "testing"

func ${name}(t *testing.T) {
	if Add(1, 2) != 3 {
		t.Fatal("wrong")
	}
}
GO
}

write_ts_test() {
  local file="$TS_DIR/$1" name="$2"
  printf "test('%s', () => { expect(true).toBe(true) })\n" "$name" > "$file"
}

write_map_json() {
  jq -n '[$ARGS.positional | range(0; length; 3) as $i
      | {ac: .[$i], file: .[$i + 1], test: .[$i + 2]}] | {entries: .}' \
    --args "$@" > "$MAP"
}

# analyze [extra args...] — run the analyzer, check on stdout to $CHECK.
analyze() {
  "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$REPO" "$@" > "$CHECK"
}

# collect_and_resolve [collector args...] — run collector + resolver, print last
# line (verdict). Fails (return 1) when the collector itself exits non-zero.
collect_and_resolve() {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" "$@" \
    || { printf 'collector failed with %s\n' "$?" >&2; return 1; }
  "$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$OUT/analysis-results.json" \
    --llm-findings "$TEST_TMP/llm.json"
}

# assert_verdict <expected> [collector args...] — run collector+resolver and
# check the last line is <expected>.
assert_verdict() {
  local want="$1"; shift
  local rc=0
  collect_and_resolve "$@" > "$TEST_TMP/verdict-out" 2>"$TEST_TMP/verdict-err" || rc=$?
  [ "$rc" -eq 0 ] || { printf 'collect_and_resolve failed (%s): %s\n' "$rc" \
    "$(cat "$TEST_TMP/verdict-err")" >&2; return 1; }
  local got
  got="$(tail -1 "$TEST_TMP/verdict-out")"
  [ "$got" = "$want" ] || { printf 'expected %s, got %s\n' "$want" "$got" >&2; return 1; }
}

# run_no_bats cmd... — run a command capturing stdout, stderr and exit code
# separately (bats `run` merges stderr into $output). Results in RNB_STDOUT,
# RNB_STDERR, RNB_RC.
run_no_bats() {
  local _so="$TEST_TMP/_so" _se="$TEST_TMP/_se" _rc=0
  "$@" > "$_so" 2> "$_se" || _rc=$?
  RNB_STDOUT="$(cat "$_so")"
  RNB_STDERR="$(cat "$_se")"
  RNB_RC=$_rc
}

# ac_is <ac> <status> <test_count>
ac_is() {
  jq -e --arg ac "$1" --arg st "$2" --argjson n "$3" \
    '[.ac_results[] | select(.ac_id == $ac)]
      | length == 1 and .[0].status == $st and .[0].test_count == $n' "$CHECK" \
    || { printf 'ac_is %s %s %s: got %s\n' "$1" "$2" "$3" \
      "$(jq -c --arg ac "$1" '[.ac_results[] | select(.ac_id == $ac)]' "$CHECK")" >&2; return 1; }
}

check_status() { jq -e --arg s "$1" '.status == $s' "$CHECK"; }

has_stacks() { jq -e --argjson want "$1" '.stacks == $want' "$CHECK"; }

no_stacks() { jq -e 'has("stacks") | not' "$CHECK"; }

map_finding_contains() {
  jq -e --arg t "$1" \
    '[.findings[] | select(.rule == "ac-coverage-map" and .blocking == true
        and (.message | contains($t)))] | length >= 1' "$CHECK"
}

no_map_findings() {
  jq -e '[.findings[] | select(.rule == "ac-coverage-map")] | length == 0' "$CHECK"
}

errored_reason_contains() {
  jq -e --arg t "$1" \
    '.checks[0].status == "errored"
      and (.checks[0] | has("ac_results") | not)
      and (.checks[0].error_reason | contains($t))' \
    "$OUT/analysis-results.json" \
    || { printf 'errored_reason_contains "%s" failed; check: %s\n' "$1" \
      "$(jq -c '.checks[0] | {status, error_reason}' "$OUT/analysis-results.json" 2>/dev/null)" >&2; return 1; }
}

# resolve_is <verdict> — resolve the analysis-results.json that is already in $OUT.
resolve_is() {
  local got rc=0
  got="$("$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$OUT/analysis-results.json" \
    --llm-findings "$TEST_TMP/llm.json" 2>&1)" || rc=$?
  local last
  last="$(printf '%s' "$got" | tail -1)"
  [ "$last" = "$1" ] || { printf 'resolve_is: expected %s, got %s (rc=%s)\n' "$1" "$last" "$rc" >&2; return 1; }
}

# ---- tests: several stacks ----

@test "several stacks: both criteria met with one check" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  analyze --stack go-dev --stack ts-dev
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  check_status passed
  has_stacks '["go-dev","ts-dev"]'
  no_map_findings
  assert_verdict APPROVE --stack go-dev --stack ts-dev
  # Envelope: one check, stacks key present
  jq -e '.checks | length == 1' "$OUT/analysis-results.json"
  jq -e '.checks[0].stacks == ["go-dev","ts-dev"]' "$OUT/analysis-results.json"
}

@test "several stacks: reversed order" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  analyze --stack ts-dev --stack go-dev
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  check_status passed
  has_stacks '["ts-dev","go-dev"]'
}

@test "several stacks: same stack twice counts once" {
  # control — last --stack wins today, so ts-dev is used; stacks key absent
  write_map_json AC2 web/label.test.ts "label shows the total"
  analyze --stack ts-dev --stack ts-dev
  ac_is AC2 "MET" 1
  no_stacks
}

@test "several stacks: ts-dev and angular-dev count a file once" {
  # control — last stack (angular-dev) discovers .spec.ts; test_count=1
  # An extra .spec.ts found by both stacks but listed by nobody: unattributed once.
  local specfile="$TS_DIR/widget.spec.ts"
  printf "describe('widget', () => { test('widget works', () => {}) })\n" > "$specfile"
  printf "test('extra test', () => {})\n" > "$TS_DIR/extra.spec.ts"
  write_map_json AC2 web/widget.spec.ts "widget works"
  analyze --stack ts-dev --stack angular-dev
  ac_is AC2 "MET" 1
  # extra.spec.ts must appear in unattributed_tests exactly once
  jq -e '[.unattributed_tests[] | select(.file == "web/extra.spec.ts")] | length == 1' "$CHECK"
}

@test "several stacks: file key-attributed in both stacks" {
  # control — last stack (angular-dev) discovers .spec.ts file with key in name
  local specfile="$TS_DIR/${KEY}-common.spec.ts"
  printf "describe('common', () => { test('AC2 label renders', () => {}) })\n" > "$specfile"
  analyze --stack ts-dev --stack angular-dev
  ac_is AC2 "MET" 1
}

@test "several stacks: key attribution without map" {
  # Both a Go and a TS file carry the story key in the name, no map needed.
  local gofile="$GO_DIR/${KEY}_add_test.go"
  printf 'package api\nimport "testing"\nfunc TestAC1Add(t *testing.T) {}\n' > "$gofile"
  local tsfile="$TS_DIR/${KEY}-label.test.ts"
  printf "test('AC2 label renders', () => {})\n" > "$tsfile"
  analyze --stack go-dev --stack ts-dev
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  has_stacks '["go-dev","ts-dev"]'
}

@test "several stacks: map entry of unpassed stack" {
  # control — only ts-dev + bash-dev, Go file not discovered; verdict REQUEST_CHANGES
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  analyze --stack ts-dev --stack bash-dev
  map_finding_contains "the file is not a discovered test file"
  ac_is AC1 "NOT MET" 0
  assert_verdict REQUEST_CHANGES --stack ts-dev --stack bash-dev
}

@test "several stacks: test name not in file" {
  # control — the last stack (ts-dev) discovers the TS file, wrong name blocks
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "WRONG NAME"
  analyze --stack go-dev --stack ts-dev
  map_finding_contains "the file has no test with that name"
  ac_is AC2 "NOT MET" 0
  assert_verdict REQUEST_CHANGES --stack go-dev --stack ts-dev
}

@test "several stacks: unknown stack among several" {
  # control — last --stack is cobol-dev (unknown), errored
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack go-dev --stack cobol-dev \
    > /dev/null 2>&1 || true
  errored_reason_contains "unknown stack: cobol-dev"
  assert_verdict BLOCKED --stack go-dev --stack cobol-dev
}

@test "several stacks: unknown stack first" {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack cobol-dev --stack go-dev \
    > /dev/null 2>&1 || true
  errored_reason_contains "unknown stack: cobol-dev"
  assert_verdict BLOCKED --stack cobol-dev --stack go-dev
}

@test "several stacks: unknown stack last" {
  # control — last --stack cobol-dev is unknown today
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" \
    --stack go-dev --stack ts-dev --stack cobol-dev > /dev/null 2>&1 || true
  errored_reason_contains "unknown stack: cobol-dev"
  assert_verdict BLOCKED --stack go-dev --stack ts-dev --stack cobol-dev
}

@test "several stacks: empty stack value" {
  # control — empty value is unknown today; check exact text
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack go-dev --stack "" \
    > /dev/null 2>&1 || true
  errored_reason_contains "unknown stack:  (exit 1)"
}

@test "several stacks: one value holding two names" {
  # control — "go-dev ts-dev" is one unknown value today
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack "go-dev ts-dev" \
    > /dev/null 2>&1 || true
  errored_reason_contains "unknown stack: go-dev ts-dev"
}

@test "several stacks: one value with a newline" {
  local nl
  nl="$(printf 'go-dev\nts-dev')"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack "$nl" \
    > /dev/null 2>&1 || true
  # Must be refused as ONE unknown stack, not split into two.
  jq -e '.checks[0].status == "errored"' "$OUT/analysis-results.json"
  errored_reason_contains "unknown stack:"
}

@test "several stacks: failed discovery in second stack" {
  local bin="$TEST_TMP/bin"
  mkdir -p "$bin"
  local real_find
  real_find="$(command -v find)"
  cat > "$bin/find" <<FAKE
#!/usr/bin/env bash
for a in "\$@"; do
  case "\$a" in *_test.go) exit 2 ;; esac
done
exec "$real_find" "\$@"
FAKE
  chmod +x "$bin/find"
  PATH="$bin:$PATH" "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev --stack go-dev \
    > /dev/null 2>&1 || true
  errored_reason_contains "test discovery failed"
  errored_reason_contains "go-dev"
  PATH="$bin:$PATH" assert_verdict BLOCKED --stack ts-dev --stack go-dev
}

@test "several stacks: time limit in second stack" {
  local bin="$TEST_TMP/bin"
  mkdir -p "$bin"
  cat > "$bin/timeout" <<'FAKE'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in *_test.go) exit 124 ;; esac
done
shift
exec "$@"
FAKE
  chmod +x "$bin/timeout"
  PATH="$bin:$PATH" "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev --stack go-dev \
    > /dev/null 2>&1 || true
  errored_reason_contains "timed out"
  errored_reason_contains "go-dev"
  PATH="$bin:$PATH" assert_verdict BLOCKED --stack ts-dev --stack go-dev
}

@test "several stacks: unreadable file of second stack" {
  # control — last --stack go-dev today; the unreadable file stops it
  chmod 000 "$GO_DIR/add_test.go"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev --stack go-dev \
    > /dev/null 2>&1 || true
  errored_reason_contains "cannot read the test names"
  errored_reason_contains "add_test.go"
  chmod 644 "$GO_DIR/add_test.go"
}

@test "several stacks: NUL byte file of second stack" {
  # control — last --stack go-dev today; the NUL file stops it
  printf 'package api\nimport "testing"\nfunc TestNul(t *testing.T) {}\x00\n' \
    > "$GO_DIR/nul_test.go"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev --stack go-dev \
    > /dev/null 2>&1 || true
  errored_reason_contains "holds a NUL byte"
  errored_reason_contains "nul_test.go"
}

@test "several stacks: ref entry of second stack" {
  # Build repo: base → story commit (adds a file) → guard commit (adds guard+test).
  local project="$TEST_TMP/refproj"
  mkdir -p "$project/.gaia/config"
  cat > "$project/.gaia/config/project-config.yaml" <<CFG
ci_cd:
  promotion_chain:
    - id: main
      branch: main
CFG
  unset PROJECT_CONFIG PROJECT_PATH
  export PROJECT_ROOT="$project" CLAUDE_PROJECT_ROOT="$project"
  local trepo="$project/code"
  git init -q "$trepo"
  _g() { git -C "$trepo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
  _g checkout -q -b main
  mkdir -p "$trepo/services/api" "$trepo/web" "$trepo/bin"
  printf "test('label shows the total', () => {})\n" > "$trepo/web/label.test.ts"
  printf 'one\n' > "$trepo/services/api/main.go"
  _g add -A && _g commit -q -m base
  local base_sha
  base_sha="$(_g rev-parse HEAD)"
  # Story commit
  printf 'two\n' >> "$trepo/services/api/main.go"
  _g add -A && _g commit -q -m story
  local story_sha
  story_sha="$(_g rev-parse HEAD)"
  # Guard commit: add guard + Go test
  cp "$GO_DIR/add_test.go" "$trepo/services/api/"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$trepo/bin/guard.sh"
  chmod +x "$trepo/bin/guard.sh"
  _g add -A && _g commit -q -m guard
  local guard_sha
  guard_sha="$(_g rev-parse HEAD)"
  # Create a detached worktree at the story commit
  local tree="$project/tree"
  _g worktree add -q --detach "$tree" "$story_sha"

  # Story folder inside project
  local sfolder="$project/artifacts/my-story"
  local sstory="$sfolder/story.md"
  local smap="$sfolder/test-ac-map.json"
  mkdir -p "$sfolder"
  write_story_two_acs "$sstory"
  # Map: AC1 ref entry (Go at guard_sha), AC2 plain entry (TS in tree)
  jq -n --arg ref "$guard_sha" '{entries: [
    {ac: "AC1", file: "services/api/add_test.go", test: "TestAddTwoNumbers", ref: $ref},
    {ac: "AC2", file: "web/label.test.ts", test: "label shows the total"}
  ]}' > "$smap"
  # Record the guard run with the real script
  "$RECORDER" --story-file "$sstory" --repo "$tree" \
    --test-file "services/api/add_test.go" --ref "$guard_sha" \
    --base "$base_sha" --head "$story_sha" \
    -- bin/guard.sh '{repo}' '{base}' '{head}'

  # Verify the fixture works with go-dev alone first (the ref entry must count).
  local sout="$TEST_TMP/refout-go"
  mkdir -p "$sout"
  "$COLLECTOR" --story-key "$KEY" --story-file "$sstory" \
    --output-dir "$sout" --test-dir "$tree" --stack go-dev
  jq '.checks[0]' "$sout/analysis-results.json" > "$CHECK"
  ac_is AC1 "MET" 1

  # Now the real test: two stacks. AC1 counted via ref in go-dev, AC2 via ts-dev.
  local sout2="$TEST_TMP/refout"
  mkdir -p "$sout2"
  "$COLLECTOR" --story-key "$KEY" --story-file "$sstory" \
    --output-dir "$sout2" --test-dir "$tree" --stack ts-dev --stack go-dev
  jq '.checks[0]' "$sout2/analysis-results.json" > "$CHECK"
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  has_stacks '["ts-dev","go-dev"]'

  # The other order: the entry is read with the rules of the stack whose
  # pattern it matches, not with those of the first or the last stack.
  "$COLLECTOR" --story-key "$KEY" --story-file "$sstory" \
    --output-dir "$sout2" --test-dir "$tree" --stack go-dev --stack ts-dev
  jq '.checks[0]' "$sout2/analysis-results.json" > "$CHECK"
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  has_stacks '["go-dev","ts-dev"]'
}

@test "several stacks: ref entry of no passed stack" {
  # Ref entry for a Go test, but only bash-dev + ts-dev are passed.
  local project="$TEST_TMP/refproj2"
  mkdir -p "$project/.gaia/config"
  cat > "$project/.gaia/config/project-config.yaml" <<CFG
ci_cd:
  promotion_chain:
    - id: main
      branch: main
CFG
  unset PROJECT_CONFIG PROJECT_PATH
  export PROJECT_ROOT="$project" CLAUDE_PROJECT_ROOT="$project"
  local trepo="$project/code"
  git init -q "$trepo"
  _g2() { git -C "$trepo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }
  _g2 checkout -q -b main
  mkdir -p "$trepo/services/api"
  cp "$GO_DIR/add_test.go" "$trepo/services/api/"
  _g2 add -A && _g2 commit -q -m init
  local head_sha
  head_sha="$(_g2 rev-parse HEAD)"

  local sfolder="$project/artifacts/ref-story"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given the files, when they are scanned, then the guard passes.
STORY
  jq -n --arg ref "$head_sha" '{entries: [
    {ac: "AC1", file: "services/api/add_test.go", test: "TestAddTwoNumbers", ref: $ref}
  ]}' > "$sfolder/test-ac-map.json"

  local sout="$TEST_TMP/refout2"
  mkdir -p "$sout"
  "$COLLECTOR" --story-key "$KEY" --story-file "$sstory" \
    --output-dir "$sout" --test-dir "$trepo" --stack bash-dev --stack ts-dev
  jq '.checks[0]' "$sout/analysis-results.json" > "$CHECK"
  map_finding_contains "not a test file of the stack"
  map_finding_contains "bash-dev"
  map_finding_contains "ts-dev"
}

@test "several stacks: single stack no stacks key" {
  # control — a single stack never emits the stacks key; today's code
  write_map_json AC2 web/label.test.ts "label shows the total"
  analyze --stack ts-dev
  no_stacks
  ac_is AC2 "MET" 1
}

@test "several stacks: __tests__ rule with go-dev passed first" {
  mkdir -p "$REPO/web/__tests__"
  printf "test('widget works', () => {})\n" > "$REPO/web/__tests__/widget.ts"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 "web/__tests__/widget.ts" "widget works"
  analyze --stack go-dev --stack ts-dev
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  has_stacks '["go-dev","ts-dev"]'
}

@test "several stacks: flutter-dev file with ts-dev passed first" {
  mkdir -p "$REPO/test"
  printf "void main() { test('widget works', () {}); }\n" > "$REPO/test/widget_test.dart"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 "test/widget_test.dart" "widget works"
  analyze --stack ts-dev --stack flutter-dev
  ac_is AC1 "NOT MET" 0
  ac_is AC2 "MET" 1
  has_stacks '["ts-dev","flutter-dev"]'
}

@test "several stacks: project in sub-folder of repository" {
  # control — both Go and TS files under the sub-folder, both MET
  local sub="$REPO/mono/app"
  mkdir -p "$sub/services/api" "$sub/web"
  cp "$GO_DIR/add_test.go" "$sub/services/api/"
  printf "test('app works', () => {})\n" > "$sub/web/app.test.ts"
  write_map_json AC1 "mono/app/services/api/add_test.go" TestAddTwoNumbers \
    AC2 "mono/app/web/app.test.ts" "app works"
  analyze --stack go-dev --stack ts-dev --test-dir "$sub"
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
}

@test "several stacks: collector single stack envelope" {
  # control — with one stack the envelope has no stacks and no undecided_test_files
  write_map_json AC2 web/label.test.ts "label shows the total"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev
  jq -e '.checks[0] | (has("stacks") | not) and (has("undecided_test_files") | not)' \
    "$OUT/analysis-results.json"
}

# ---- tests: --print-stacks ----

@test "print-stacks: map and File List produce stack args" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  story_with "$STORY" \
    '- `services/api/add_test.go`' \
    '- `web/label.test.ts`'
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' \
    '--stack' 'bash-dev' \
    '--stack' 'go-dev' \
    '--stack' 'ts-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

# -- File List form tests --

_fl_assert() {
  # $1 = form name, $2 = File List line, $3 = expected stack
  local sfolder="$TEST_TMP/fl-${BATS_TEST_NUMBER}"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "$2"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf '%s: exit %s: %s\n' "$1" "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' "$3")"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf '%s: expected:\n%s\ngot:\n%s\n' "$1" "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

# _fl_exact <name> <expected output> <story_with lines...>
_fl_exact() {
  local _fe_name="$1" _fe_want="$2"; shift 2
  local sfolder="$TEST_TMP/fl-${BATS_TEST_NUMBER}"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "$@"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf '%s: exit %s: %s\n' "$_fe_name" "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  [ "$RNB_STDOUT" = "$_fe_want" ] || {
    printf '%s: expected:\n%s\ngot:\n%s\n' "$_fe_name" "$_fe_want" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: File List bullet" {
  _fl_assert bullet "- services/api/add_test.go" go-dev
}

@test "print-stacks: File List checkbox" {
  _fl_assert checkbox "- [x] services/api/add_test.go" go-dev
}

@test "print-stacks: File List arrow left" {
  _fl_assert "arrow-left" "services/api/add_test.go → changed" go-dev
}

@test "print-stacks: File List arrow right" {
  _fl_assert "arrow-right" "changed → services/api/add_test.go" go-dev
}

@test "print-stacks: File List table row" {
  _fl_assert "table" "| services/api/add_test.go | modified |" go-dev
}

@test "print-stacks: File List plain text" {
  _fl_assert "plain" "services/api/add_test.go" go-dev
}

@test "print-stacks: File List sub-heading" {
  local sfolder="$TEST_TMP/fl-subhead"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "### Tests" "services/api/add_test.go"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'sub-heading: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: File List link" {
  _fl_assert "link" "[add_test.go](services/api/add_test.go)" go-dev
}

@test "print-stacks: File List code block preserves section" {
  local sfolder="$TEST_TMP/fl-code"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  # A # inside a code block does NOT end the File List section.
  story_with "$sstory" '```' '# comment, not heading' '```' 'services/api/add_test.go'
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'code-block: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: File List path inside code block counts" {
  local sfolder="$TEST_TMP/fl-incode"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" '```' 'services/api/add_test.go' '```'
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'in-code: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: File List backtick" {
  _fl_assert "backtick" '- `services/api/add_test.go`' go-dev
}

@test "print-stacks: File List backtick with spaces" {
  # Path with space inside backticks — only right when the whole span is read.
  mkdir -p "$REPO/test/my screens" 2>/dev/null || true
  _fl_assert "backtick-spaces" '- `test/my screens/login_test.dart`' flutter-dev
}

@test "print-stacks: File List CRLF" {
  local sfolder="$TEST_TMP/fl-crlf"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  printf -- '---\r\nkey: "%s"\r\ntitle: "t"\r\nstatus: review\r\npriority: "P1"\r\n---\r\n\r\n# Story\r\n\r\n## Acceptance Criteria\r\n\r\n- [x] **AC1:** Given a thing, when it is used, then it works.\r\n\r\n## File List\r\n\r\n- services/api/add_test.go\r\n' "$KEY" > "$sstory"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'crlf: exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'crlf: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: File List two paths per line" {
  local sfolder="$TEST_TMP/fl-two"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "services/api/add_test.go web/label.test.ts"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev' '--stack' 'ts-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'two-per-line: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: File List path colon line number" {
  _fl_assert "path:12" "services/api/add_test.go:12" go-dev
}

@test "print-stacks: File List dot-slash path" {
  _fl_assert "dot-slash" "./services/api/add_test.go" go-dev
}

@test "print-stacks: File List absolute path" {
  _fl_assert "absolute" "/home/user/repo/services/api/add_test.go" go-dev
}

@test "print-stacks: File List backtick colon line number" {
  _fl_assert "backtick-colon" '- `x_test.go:12`' go-dev
}

@test "print-stacks: File List bold markers" {
  _fl_assert "bold" '- **x_test.go**' go-dev
}

@test "print-stacks: File List anchor" {
  _fl_assert "anchor" '- x_test.go#L12' go-dev
}

@test "print-stacks: File List command in span" {
  _fl_assert "cmd-span" '- `go test ./x_test.go`' go-dev
}

@test "print-stacks: File List __tests__ path without suffix" {
  _fl_assert "tests-dir" '- __tests__/x.ts' ts-dev
}

@test "print-stacks: File List backtick in sub-heading" {
  _fl_exact "backtick-subhead" "$(printf '%s\n' '--stack' 'go-dev')" '### `x_test.go`'
}

@test "print-stacks: File List text before backtick" {
  _fl_exact "text-before" "$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'go-dev')" 'web/a.test.ts and `x_test.go`'
}

@test "print-stacks: File List two paths in one span" {
  _fl_exact "two-span" "$(printf '%s\n' '--stack' 'go-dev' '--stack' 'ts-dev')" '- `x_test.go web/a.test.ts`'
}

@test "print-stacks: File List arrow without blanks" {
  _fl_exact "arrow-noblank" "$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'go-dev')" '- a.test.ts->x_test.go'
}

@test "print-stacks: File List indented hash keeps section" {
  _fl_exact "ind-hash" "$(printf '%s\n' '--stack' 'go-dev')" "   # note" "- x_test.go"
}

@test "print-stacks: File List unclosed backtick" {
  _fl_exact "unclosed" "$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'go-dev')" 'web/a.test.ts `x_test.go'
}

@test "print-stacks: File List undecided names within each other" {
  _fl_exact "within" "$(printf '%s\n' '--undecided' 'lib/my order_test.rb' '--undecided' 'order_test.rb')" '- `lib/my order_test.rb`' '- order_test.rb'
}

@test "print-stacks: section ends at next heading of same level" {
  local sfolder="$TEST_TMP/fl-end"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a thing, when it is used, then it works.

## File List

- services/api/add_test.go

## Other Section

- web/label.test.ts
STORY
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  # Only go-dev (from the File List section), not ts-dev (from Other Section).
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'section-end: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: fixed-list order ts-dev before angular-dev" {
  local sfolder="$TEST_TMP/fl-fixed"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "- web/widget.spec.ts"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'ts-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'fixed-order: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: passed angular-dev stays the stack" {
  local sfolder="$TEST_TMP/fl-angular"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "- web/widget.spec.ts"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" \
    --stack angular-dev --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'angular-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'angular-stays: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: first-mention order of inferred stacks" {
  local sfolder="$TEST_TMP/fl-order"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "- services/api/add_test.go" "- web/label.test.ts"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev' '--stack' 'ts-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'first-mention: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: ref entries feed it" {
  local sfolder="$TEST_TMP/fl-ref"
  local sstory="$sfolder/story.md"
  local smap="$sfolder/test-ac-map.json"
  mkdir -p "$sfolder"
  write_story_two_acs "$sstory"  # no File List section
  jq -n '{entries: [{ac: "AC1", file: "services/api/add_test.go", test: "TestAdd", ref: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}]}' > "$smap"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'ref-feed: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: evidence entries do not feed it" {
  local sfolder="$TEST_TMP/fl-ev"
  local sstory="$sfolder/story.md"
  local smap="$sfolder/test-ac-map.json"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a thing, when it is used, then it works.
STORY
  printf '{"entries": [{"ac": "AC1", "evidence": "ev-1"}]}\n' > "$smap"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || {
    printf 'expected empty output, got:\n%s\n' "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: bare words without dot or slash are not undecided" {
  _fl_exact "bareword" "$(printf '%s\n' '--stack' 'go-dev')" \
    "- Added tests for the parser" \
    '- `tests` folder' \
    '- `a_test.go`: spec for add' \
    "- Spec."
}

@test "print-stacks: File List plain text heading" {
  _fl_exact "plain-head" "$(printf '%s\n' '--stack' 'go-dev')" "### services/api/add_test.go"
}

@test "print-stacks: not undecided" {
  # Files that must NOT appear as undecided: helpers, excluded endings, false friends.
  local sfolder="$TEST_TMP/fl-notund"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" \
    "- test_helper.bash" \
    "- test-helper.ts" \
    "- test-plan.md" \
    "- tests/data.json" \
    "- tests/snapshot.snap" \
    "- results.csv" \
    "- test-report.html" \
    "- test-config.yaml" \
    "- test-config.yml" \
    "- test-output.txt" \
    "- latest.rb" \
    "- contest.rb" \
    "- src/main.rs"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || {
    printf 'expected empty (no undecided), got:\n%s\n' "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: undecided file" {
  local sfolder="$TEST_TMP/fl-undec"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" "- lib/order_test.rb"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--undecided' 'lib/order_test.rb')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'undecided: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: undecided patterns" {
  # Various undecided patterns: test/tests/spec boundary, CamelCase, .cy.
  local sfolder="$TEST_TMP/fl-undpat"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" \
    "- lib/order_test.rb" \
    "- OrderTest.php" \
    "- OrderTests.cs" \
    "- OrderSpec.groovy" \
    "- login.cy.rb"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' \
    '--undecided' 'lib/order_test.rb' \
    '--undecided' 'OrderTest.php' \
    '--undecided' 'OrderTests.cs' \
    '--undecided' 'OrderSpec.groovy' \
    '--undecided' 'login.cy.rb')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'undecided-patterns: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: undecided from map file no stack matches" {
  local sfolder="$TEST_TMP/fl-undmap"
  local sstory="$sfolder/story.md"
  local smap="$sfolder/test-ac-map.json"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a thing, when it is used, then it works.
STORY
  printf '{"entries": [{"ac": "AC1", "file": "tests/run.sh", "test": "mytest"}]}\n' > "$smap"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--undecided' 'tests/run.sh')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'undecided-map: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: several undecided in order deduped" {
  local sfolder="$TEST_TMP/fl-sevund"
  local sstory="$sfolder/story.md"
  local smap="$sfolder/test-ac-map.json"
  mkdir -p "$sfolder"
  # Map names order_test.rb; File List also names it plus another.
  printf '{"entries": [{"ac": "AC1", "file": "lib/order_test.rb", "test": "mytest"}]}\n' > "$smap"
  story_with "$sstory" "- lib/order_test.rb" "- OrderTest.php"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' \
    '--undecided' 'lib/order_test.rb' \
    '--undecided' 'OrderTest.php')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'sev-undecided: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: undecided paths with special characters" {
  local sfolder="$TEST_TMP/fl-undspec"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" \
    '- `lib/my order_test.rb`' \
    '- `lib/a"b_test.rb`' \
    '- `lib/a\b_test.rb`'
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' \
    '--undecided' 'lib/my order_test.rb' \
    '--undecided' 'lib/a"b_test.rb' \
    '--undecided' 'lib/a\b_test.rb')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'special-chars: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
  # Give them to the collector: undecided_test_files must hold the three unchanged.
  "$COLLECTOR" --story-key "$KEY" --story-file "$sstory" \
    --output-dir "$OUT" --test-dir "$REPO" --stack bash-dev \
    --undecided 'lib/my order_test.rb' \
    --undecided 'lib/a"b_test.rb' \
    --undecided 'lib/a\b_test.rb'
  jq -e '.checks[0].undecided_test_files == ["lib/my order_test.rb","lib/a\"b_test.rb","lib/a\\b_test.rb"]' \
    "$OUT/analysis-results.json"
}

@test "print-stacks: no File List section" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'no-fl: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: without any passed stack" {
  # No --stack given; only the stacks of the files appear.
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'no-passed: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: broken map via collector" {
  printf '{bad json' > "$MAP"
  run_no_bats "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || { printf 'expected empty stdout\n' >&2; return 1; }
  case "$RNB_STDERR" in *test-ac-map.json*) ;; *) printf 'stderr missing map name\n' >&2; return 1;; esac
  errored_reason_contains "test-ac-map.json"
  resolve_is BLOCKED
}

@test "print-stacks: unreadable story via collector" {
  local bad="$TEST_TMP/no-such-story.md"
  run_no_bats "$COLLECTOR" --story-key "$KEY" --story-file "$bad" \
    --output-dir "$OUT" --test-dir "$REPO" --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || { printf 'expected empty stdout\n' >&2; return 1; }
  case "$RNB_STDERR" in *"$bad"*) ;; *) printf 'stderr missing path\n' >&2; return 1;; esac
  errored_reason_contains "$bad"
  resolve_is BLOCKED
}

@test "print-stacks: unknown passed stack via collector" {
  run_no_bats "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack cobol-dev --print-stacks
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || { printf 'expected empty stdout\n' >&2; return 1; }
  case "$RNB_STDERR" in *"unknown stack: cobol-dev"*) ;; *) printf 'stderr missing stack\n' >&2; return 1;; esac
  errored_reason_contains "unknown stack: cobol-dev"
  resolve_is BLOCKED
}

@test "print-stacks: errored result left by collector" {
  printf '{bad json' > "$MAP"
  run_no_bats "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 1 ]
  jq -e '.checks[0].status == "errored"' "$OUT/analysis-results.json"
}

@test "print-stacks: older result replaced on failure" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack go-dev --stack ts-dev
  jq -e '.checks[0].status != "errored"' "$OUT/analysis-results.json"
  # Break the map and run --print-stacks; must overwrite with errored.
  printf '{bad json' > "$MAP"
  run_no_bats "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 1 ]
  jq -e '.checks[0].status == "errored"' "$OUT/analysis-results.json"
}

@test "print-stacks: undecided recorded in check" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" \
    --stack go-dev --stack ts-dev --undecided "lib/order_test.rb"
  jq -e '.checks[0].undecided_test_files == ["lib/order_test.rb"]' \
    "$OUT/analysis-results.json"
}

@test "print-stacks: undecided recorded when errored" {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack cobol-dev \
    --undecided "lib/order_test.rb" > /dev/null 2>&1 || true
  jq -e '.checks[0].status == "errored"' "$OUT/analysis-results.json"
  jq -e '.checks[0].undecided_test_files == ["lib/order_test.rb"]' \
    "$OUT/analysis-results.json"
}

@test "print-stacks: round trip" {
  # Lines from --print-stacks, given unchanged to collector, produce stacks and undecided_test_files.
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  story_with "$STORY" "- services/api/add_test.go" "- web/label.test.ts" "- lib/order_test.rb"
  run_no_bats "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'print-stacks failed: %s\n' "$RNB_STDERR" >&2; return 1; }
  # Feed the lines to the collector
  local args=()
  while IFS= read -r line; do
    args+=("$line")
  done <<< "$RNB_STDOUT"
  local out2="$TEST_TMP/out2"
  mkdir -p "$out2"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$out2" --test-dir "$REPO" "${args[@]}"
  jq -e '.checks[0].stacks == ["bash-dev","go-dev","ts-dev"]' "$out2/analysis-results.json"
  jq -e '.checks[0].undecided_test_files == ["lib/order_test.rb"]' "$out2/analysis-results.json"
}

@test "print-stacks: SKILL.md bash block end to end" {
  local block
  block="$(awk '
    /Collector invocation/ { found = 1 }
    found && /^```bash/ { cap = 1; next }
    cap && /^```/ { exit }
    cap { print }
  ' "$SKILL_MD")"
  [ -n "$block" ] || { printf 'could not extract bash block\n' >&2; return 1; }
  case "$block" in
    *print-stacks*) ;;
    *) printf 'SKILL.md block does not contain --print-stacks\n' >&2; return 1 ;;
  esac

  local proj="$TEST_TMP/skillmd-proj"
  mkdir -p "$proj/.gaia/state/review/qa-tests/$KEY" "$proj/services/api" "$proj/web"
  cp "$GO_DIR/add_test.go" "$proj/services/api/"
  printf "test('label shows the total', () => {})\n" > "$proj/web/label.test.ts"
  git init -q "$proj"
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false add -A
  git -C "$proj" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
  local sfolder="$proj/artifacts/my-story"
  mkdir -p "$sfolder"
  write_story_two_acs "$sfolder/story.md"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  cp "$MAP" "$sfolder/test-ac-map.json"

  local plugin_root="$BATS_TEST_DIRNAME/.."
  _fill_block() {
    sed \
      -e "s|\.gaia/state/review/qa-tests/{story_key}|$proj/.gaia/state/review/qa-tests/$KEY|g" \
      -e "s|{story_key}|$KEY|g" \
      -e "s|{story_file_path}|$sfolder/story.md|g" \
      -e "s|{test_dir}|$proj|g" \
      -e "s|{stack}|go-dev|g" \
      -e 's|\[--model {model}\]||g' \
      -e "s|{model}|test|g" \
      -e 's|\${CLAUDE_PLUGIN_ROOT}|'"$plugin_root"'|g'
  }
  local filled
  filled="$(printf '%s\n' "$block" | _fill_block)"

  # Success path
  local script="$TEST_TMP/skillmd-run.sh"
  printf '#!/bin/bash\nset -euo pipefail\n%s\n' "$filled" > "$script"
  chmod +x "$script"
  run /bin/bash "$script"
  [ "$status" -eq 0 ] || { printf 'success: %s\n' "${lines[*]}" >&2; return 1; }
  jq -e '.checks[0].status != "errored"' "$proj/.gaia/state/review/qa-tests/$KEY/analysis-results.json"
  jq -e '[.checks[0].ac_results[] | select(.status == "MET")] | length == 2' \
    "$proj/.gaia/state/review/qa-tests/$KEY/analysis-results.json"

  # Failure path: break the map
  printf '{bad json' > "$sfolder/test-ac-map.json"
  local script_fail="$TEST_TMP/skillmd-fail.sh"
  filled="$(printf '%s\n' "$block" | _fill_block)"
  printf '#!/bin/bash\nset -euo pipefail\n%s\n' "$filled" > "$script_fail"
  chmod +x "$script_fail"
  run /bin/bash "$script_fail"
  [ "$status" -ne 0 ] || {
    printf 'failure path should exit non-zero\n' >&2; return 1
  }
  jq -e '.checks[0].status == "errored"' \
    "$proj/.gaia/state/review/qa-tests/$KEY/analysis-results.json"
}

# ---- one-stack collector messages (AC5) ----

@test "one-stack collector: unknown stack has script name in reason" {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack cobol-dev \
    > /dev/null 2>&1 || true
  local reason
  reason="$(jq -r '.checks[0].error_reason' "$OUT/analysis-results.json")"
  case "$reason" in *"ac-coverage-analyzer.sh: unknown stack: cobol-dev"*)
    ;; *) printf 'expected script name in reason, got: %s\n' "$reason" >&2; return 1;; esac
}

@test "one-stack collector: broken map and unknown stack names the map" {
  printf '{bad json' > "$MAP"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack cobol-dev \
    > /dev/null 2>&1 || true
  local reason
  reason="$(jq -r '.checks[0].error_reason' "$OUT/analysis-results.json")"
  case "$reason" in *"test-ac-map.json"*)
    ;; *) printf 'expected map name in reason, got: %s\n' "$reason" >&2; return 1;; esac
}

@test "one-stack collector: inaccessible test-dir and unknown stack names test-dir" {
  local nodir="$TEST_TMP/noaccess"
  mkdir -p "$nodir"
  chmod 000 "$nodir"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$nodir" --stack cobol-dev \
    > /dev/null 2>&1 || true
  chmod 755 "$nodir"
  local reason
  reason="$(jq -r '.checks[0].error_reason' "$OUT/analysis-results.json")"
  case "$reason" in *"not accessible"*|*"not a directory"*)
    ;; *) printf 'expected test-dir in reason, got: %s\n' "$reason" >&2; return 1;; esac
}

@test "one-stack collector: undecided path with newline" {
  local nl_path
  nl_path="$(printf 'lib/my\ntest.rb')"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev \
    --undecided "$nl_path"
  jq -e '.checks[0].undecided_test_files | length == 1' "$OUT/analysis-results.json" || {
    printf 'expected 1 undecided entry, got: %s\n' \
      "$(jq -c '.checks[0].undecided_test_files' "$OUT/analysis-results.json")" >&2; return 1
  }
  # The path contains a literal newline; jq --arg interprets \n as two
  # characters, so compare via a file with the actual bytes.
  printf '%s' "$nl_path" > "$TEST_TMP/nl-want"
  jq -j '.checks[0].undecided_test_files[0]' "$OUT/analysis-results.json" > "$TEST_TMP/nl-got"
  cmp "$TEST_TMP/nl-want" "$TEST_TMP/nl-got" || {
    printf 'expected newline path preserved, got: %s\n' \
      "$(cat "$TEST_TMP/nl-got" | od -c | head -3)" >&2; return 1
  }
}

@test "collector: fallback without jq writes undecided" {
  # Stub jq so it always fails; the hand-written fallback must still write
  # valid JSON that includes undecided_test_files.
  local bin="$TEST_TMP/nojq-bin"
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 1\n' > "$bin/jq"
  chmod +x "$bin/jq"
  local real_jq
  real_jq="$(command -v jq)"
  local out2="$TEST_TMP/nojq-out"
  mkdir -p "$out2"
  PATH="$bin:$PATH" "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$out2" --test-dir "$REPO" --stack ts-dev \
    --undecided "a b_test.rb" --undecided "c d_test.rb" \
    > /dev/null 2>&1 || true
  # The result must be valid JSON (checked by the real jq).
  "$real_jq" -e '.' "$out2/analysis-results.json" > /dev/null || {
    printf 'result is not valid JSON: %s\n' "$(cat "$out2/analysis-results.json")" >&2; return 1
  }
  "$real_jq" -e '.checks[0].undecided_test_files == ["a b_test.rb","c d_test.rb"]' \
    "$out2/analysis-results.json" || {
    printf 'undecided wrong: %s\n' \
      "$("$real_jq" -c '.checks[0].undecided_test_files' "$out2/analysis-results.json")" >&2; return 1
  }
}

@test "collector: undecided path starting with dash" {
  # A path that starts with - must not be eaten by jq --args.
  write_map_json AC2 web/label.test.ts "label shows the total"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev \
    --undecided "-odd_test.rb" --undecided "--odd_test.rb"
  jq -e '.checks[0].undecided_test_files == ["-odd_test.rb","--odd_test.rb"]' \
    "$OUT/analysis-results.json" || {
    printf 'dash paths wrong: %s\n' \
      "$(jq -c '.checks[0].undecided_test_files' "$OUT/analysis-results.json")" >&2; return 1
  }
}

@test "collector: undecided dash path in errored result" {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack cobol-dev \
    --undecided "-odd_test.rb" --undecided "--odd_test.rb" \
    > /dev/null 2>&1 || true
  jq -e '.checks[0].status == "errored"' "$OUT/analysis-results.json"
  jq -e '.checks[0].undecided_test_files == ["-odd_test.rb","--odd_test.rb"]' \
    "$OUT/analysis-results.json" || {
    printf 'dash paths in errored wrong: %s\n' \
      "$(jq -c '.checks[0].undecided_test_files' "$OUT/analysis-results.json")" >&2; return 1
  }
}

# ---- review round corrections ----

@test "awk bracket expressions have no backslash-escaped brackets" {
  # POSIX leaves backslash inside [...] undefined; busybox awk ends the
  # class at \]. The awk program must use ] first instead: [][...].
  # Scan the awk block between "LC_ALL=C awk" and the closing "STORY_FILE".
  # A bracket expression /[...chars...]/ must not use \[ or \] inside:
  # POSIX leaves backslash inside [...] undefined. Only lines with a
  # bracket expression (gsub or match with /[) matter; standalone /^\[/
  # or /\]$/ are fine.
  local bad bsl
  bsl='\'
  bad="$(sed -n '/LC_ALL=C awk/,/STORY_FILE/{ /^[[:space:]]*#/d; p; }' "$ANALYZER" \
    | grep 'gsub.*\/' | grep -F "${bsl}[${bsl}]" || true)"
  [ -z "$bad" ] || {
    printf 'found \\[\\] inside bracket expression:\n%s\n' "$bad" >&2; return 1
  }
}

@test "File List: BSD head without negative count" {
  # A head that refuses -n -1 must not break --print-stacks.
  local bin="$TEST_TMP/bsdhead-bin"
  mkdir -p "$bin"
  local real_head
  real_head="$(command -v head)"
  cat > "$bin/head" <<FAKE
#!/bin/sh
for a in "\$@"; do
  case "\$a" in -[0-9]*|-n\ -[0-9]*) echo "head: illegal line count -- -1" >&2; exit 1;; esac
done
exec "$real_head" "\$@"
FAKE
  chmod +x "$bin/head"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  story_with "$STORY" \
    '- services/api/add_test.go' \
    '- web/label.test.ts'
  PATH="$bin:$PATH" run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --stack bash-dev --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  # Stderr must not contain head's error — that leaks an internal detail.
  case "$RNB_STDERR" in *"illegal line count"*)
    printf 'head error leaked to stderr: %s\n' "$RNB_STDERR" >&2; return 1;; esac
  local expected
  expected="$(printf '%s\n' \
    '--stack' 'bash-dev' \
    '--stack' 'go-dev' \
    '--stack' 'ts-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'bsd-head: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "File List: incomplete awk output is refused" {
  local bin="$TEST_TMP/truncawk-bin"
  mkdir -p "$bin"
  local real_awk
  real_awk="$(command -v awk)"
  cat > "$bin/awk" <<FAKE
#!/bin/sh
# Drop the last line of this program only (the found-record).
for a in "\$@"; do case "\$a" in */story.md) exec "$real_awk" "\$@" | sed '\$ d'; exit;; esac; done
exec "$real_awk" "\$@"
FAKE
  chmod +x "$bin/awk"
  story_with "$STORY" '- x_test.go'
  PATH="$bin:$PATH" run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  case "$RNB_STDERR" in *"incomplete"*)
    ;; *) printf 'expected incomplete message, got: %s\n' "$RNB_STDERR" >&2; return 1;; esac
}

@test "File List: unclosed brace does not protect commas" {
  _fl_exact "unclosed-brace" "$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'go-dev')" \
    'x{y a.test.ts,b_test.go'
}

@test "File List: comma separates outside spans" {
  _fl_exact "comma-sep" "$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'go-dev')" \
    "web/a.test.ts,api/b_test.go"
}

@test "File List: comma with brace groups" {
  local _exp
  _exp="$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'go-dev' '--stack' 'bash-dev')"
  _fl_exact "comma-brace" "$_exp" \
    'x.test.ts,web/{a,b}_test.go,c.bats'
}

@test "File List: awk failure gives exit 1 not note" {
  local bin="$TEST_TMP/badawk-bin"
  mkdir -p "$bin"
  local real_awk
  real_awk="$(command -v awk)"
  cat > "$bin/awk" <<FAKE
#!/bin/sh
for a in "\$@"; do case "\$a" in */story.md) echo "deliberate awk failure" >&2; exit 2;; esac; done
exec "$real_awk" "\$@"
FAKE
  chmod +x "$bin/awk"
  run_no_bats env PATH="$bin:$PATH" "$ANALYZER" --story-file "$STORY" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  case "$RNB_STDERR" in *"cannot read the File List"*)
    ;; *) printf 'expected awk-failure message, got: %s\n' "$RNB_STDERR" >&2; return 1;; esac
  # Through the collector: errored and BLOCKED
  local out2="$TEST_TMP/awkfail-out"
  mkdir -p "$out2"
  PATH="$bin:$PATH" "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$out2" --test-dir "$REPO" --stack ts-dev --print-stacks \
    > /dev/null 2>&1 || true
  jq -e '.checks[0].status == "errored"' "$out2/analysis-results.json"
  cp "$out2/analysis-results.json" "$OUT/analysis-results.json"
  resolve_is BLOCKED
}

@test "File List: nested brace expansion" {
  _fl_exact "nested-brace" "$(printf '%s\n' \
    '--undecided' 'a/c_test.rb' \
    '--undecided' 'a/d_test.rb' \
    '--undecided' 'b/c_test.rb' \
    '--undecided' 'b/d_test.rb')" \
    '- {a,b}/{c,d}_test.rb'
}

@test "File List: level 1 heading ends section" {
  local sfolder="$TEST_TMP/fl-h1end"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "t"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a b, when c d, then e f.

## File List

- x_test.go

# Other

- z.bats
STORY
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'h1-end: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "undecided: positive names from the review" {
  _fl_exact "pos-names" "$(printf '%s\n' \
    '--undecided' 'test/app.e2e-spec.ts' \
    '--undecided' 'app/foo-test.js' \
    '--undecided' 'tests/login-test.rs' \
    '--undecided' 'tests/run-tests.sh' \
    '--undecided' 'src/test/java/TestOrder.java' \
    '--undecided' 'src/test/java/OrderIT.java' \
    '--undecided' 'spec/helpers/url_helper_spec.rb' \
    '--undecided' 'app/ApiHelperTest.php' \
    '--undecided' 'e2e/login.e2e.ts' \
    '--undecided' 'web/__tests__/a.mjs' \
    '--undecided' 'tests/integration.rs' \
    '--undecided' 'tests/order.sh' \
    '--undecided' 'src/test_x.rs' \
    '--undecided' 'lib/x.spec.rb')" \
    "- test/app.e2e-spec.ts" \
    "- app/foo-test.js" \
    "- tests/login-test.rs" \
    "- tests/run-tests.sh" \
    "- src/test/java/TestOrder.java" \
    "- src/test/java/OrderIT.java" \
    "- spec/helpers/url_helper_spec.rb" \
    "- app/ApiHelperTest.php" \
    "- e2e/login.e2e.ts" \
    "- web/__tests__/a.mjs" \
    "- tests/integration.rs" \
    "- tests/order.sh" \
    "- src/test_x.rs" \
    "- lib/x.spec.rb"
}

@test "undecided: negative names from the review" {
  local sfolder="$TEST_TMP/fl-neg"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" \
    "- test_helper.bash" \
    "- test-helper.ts" \
    "- test-plan.md" \
    "- tests/data.json" \
    "- tests/snapshot.snap" \
    "- results.csv" \
    "- test-report.html" \
    "- test-config.yaml" \
    "- test-config.yml" \
    "- test-output.txt" \
    "- latest.rb" \
    "- contest.rb" \
    "- src/main.rs" \
    "- tests/component-manifest.tsv" \
    "- tests/helpers.rb" \
    "- CHANGELOG/tests" \
    "- src/audit.ts" \
    "- src/latest.rs" \
    "- docs/manifest.go"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || {
    printf 'expected empty (no undecided), got:\n%s\n' "$RNB_STDOUT" >&2; return 1
  }
}

@test "clean: repeat stripping and brace expansion" {
  _fl_exact "clean-repeat" "$(printf '%s\n' \
    '--stack' 'go-dev' \
    '--stack' 'ts-dev')" \
    '- **x_test.go:12**' \
    '- ~~y_test.go~~' \
    '- _x_test.go_' \
    '- **__x_test.go__**' \
    '- x_test.go#L10-L20' \
    '- web/a.test.{ts,tsx}'
}

@test "File List: bold label starts section" {
  local sfolder="$TEST_TMP/fl-boldlabel"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a b, when c d, then e f.

**File List:**

- x_test.go
STORY
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'bold-label: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "File List: tab after hash in heading" {
  local sfolder="$TEST_TMP/fl-tabhead"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  printf -- '---\nkey: "%s"\ntitle: "t"\nstatus: review\npriority: "P1"\n---\n\n# Story\n\n## Acceptance Criteria\n\n- [x] **AC1:** Given a b, when c d, then e f.\n\n##\tFile List\n\n- x_test.go\n' "$KEY" > "$sstory"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--stack' 'go-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'tab-head: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "File List: spans split at blanks and tabs" {
  local _exp
  _exp="$(printf '%s\n' '--stack' 'go-dev' '--stack' 'ts-dev')"
  _fl_exact "span-tab" "$_exp" \
    "$(printf -- '- `x_test.go\tweb/a.test.ts`')"
}

@test "File List: one-line fence" {
  _fl_exact "one-line-fence" "$(printf '%s\n' '--stack' 'go-dev')" \
    '```x_test.go```'
}

@test "File List: level 1 heading does not open section" {
  local sfolder="$TEST_TMP/fl-h1"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "Show the file list"
status: review
priority: "P1"
---

# Show the file list

## Acceptance Criteria

- [x] **AC1:** Given a b, when c d, then e f.

## Notes

- run.bats is the entry point
STORY
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || {
    printf 'h1: expected empty, got:\n%s\n' "$RNB_STDOUT" >&2; return 1
  }
}

@test "File List: note on stderr when no section" {
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  case "$RNB_STDERR" in *"note: no File List section"*)
    ;; *) printf 'expected note on stderr, got: %s\n' "$RNB_STDERR" >&2; return 1;; esac
}

@test "File List: note passed through collector stderr" {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack ts-dev --print-stacks \
    > "$TEST_TMP/ps-out" 2> "$TEST_TMP/ps-err"
  case "$(cat "$TEST_TMP/ps-err")" in *"note: no File List section"*)
    ;; *) printf 'expected note on collector stderr, got: %s\n' "$(cat "$TEST_TMP/ps-err")" >&2; return 1;; esac
}

@test "File List: heading with 4 blanks does not open section" {
  local sfolder="$TEST_TMP/fl-4blank"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "t"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a b, when c d, then e f.

    ## File List

- x_test.go
STORY
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  [ -z "$RNB_STDOUT" ] || {
    printf '4blank: expected empty, got:\n%s\n' "$RNB_STDOUT" >&2; return 1
  }
}

@test "analyzer: unreadable story exits 1 with message" {
  local bad="$TEST_TMP/no-such-story.md"
  run_no_bats "$ANALYZER" --story-file "$bad" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  case "$RNB_STDERR" in *"story file not readable"*"$bad"*)
    ;; *) printf 'expected path in stderr, got: %s\n' "$RNB_STDERR" >&2; return 1;; esac
}

@test "print-stacks: errored result stays after success" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" --stack go-dev --print-stacks \
    > /dev/null 2>&1
  jq -e '.checks[0].status == "errored"' "$OUT/analysis-results.json"
  jq -e '.checks[0].error_reason | contains("was not started with the stacks")' "$OUT/analysis-results.json" || {
    printf 'expected stacks reason, got: %s\n' \
      "$(jq -r '.checks[0].error_reason' "$OUT/analysis-results.json")" >&2; return 1
  }
}

@test "print-stacks: end to end with blanks in paths" {
  local proj="$TEST_TMP/blank proj"
  local plugin="$proj/my plugin"
  mkdir -p "$plugin/skills/gaia-qa-tests/scripts" "$plugin/scripts" "$proj/repo/services/api" "$proj/repo/web" \
    "$proj/.gaia/state/review/qa-tests/$KEY" "$proj/artifacts/my story"
  cp "$ANALYZER" "$plugin/skills/gaia-qa-tests/scripts/"
  cp "$COLLECTOR" "$plugin/skills/gaia-qa-tests/scripts/"
  cp "$RESOLVER" "$plugin/scripts/"
  cp "$GO_DIR/add_test.go" "$proj/repo/services/api/"
  printf "test('label shows the total', () => {})\n" > "$proj/repo/web/label.test.ts"
  git init -q "$proj/repo"
  git -C "$proj/repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false add -A
  git -C "$proj/repo" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
  write_story_two_acs "$proj/artifacts/my story/story.md"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  cp "$MAP" "$proj/artifacts/my story/test-ac-map.json"
  local block
  block="$(awk '
    /Collector invocation/ { found = 1 }
    found && /^```bash/ { cap = 1; next }
    cap && /^```/ { exit }
    cap { print }
  ' "$SKILL_MD")"
  [ -n "$block" ] || { printf 'could not extract bash block\n' >&2; return 1; }
  local filled
  filled="$(printf '%s\n' "$block" | sed \
    -e "s|\.gaia/state/review/qa-tests/{story_key}|$proj/.gaia/state/review/qa-tests/$KEY|g" \
    -e "s|{story_key}|$KEY|g" \
    -e "s|{story_file_path}|$proj/artifacts/my story/story.md|g" \
    -e "s|{test_dir}|$proj/repo|g" \
    -e "s|{stack}|go-dev|g" \
    -e 's|\[--model {model}\]||g' \
    -e "s|{model}|test|g" \
    -e 's|\${CLAUDE_PLUGIN_ROOT}|'"$plugin"'|g')"
  local script="$TEST_TMP/blank-run.sh"
  printf '#!/bin/bash\nset -euo pipefail\n%s\n' "$filled" > "$script"
  chmod +x "$script"
  run /bin/bash "$script"
  [ "$status" -eq 0 ] || { printf 'exit %s: %s\n' "$status" "${lines[*]}" >&2; return 1; }
  jq -e '[.checks[0].ac_results[] | select(.status == "MET")] | length == 2' \
    "$proj/.gaia/state/review/qa-tests/$KEY/analysis-results.json"
}

@test "SKILL.md mentions undecided_test_files in report text" {
  grep -q 'undecided_test_files' "$SKILL_MD" || {
    printf 'SKILL.md does not mention undecided_test_files\n' >&2; return 1
  }
}

@test "single stack: tab in filename gives same error as before" {
  local tab
  tab="$(printf '\t')"
  local trepo="$TEST_TMP/tab-repo"
  mkdir -p "$trepo/web"
  printf "test('hello', () => {})\n" > "$trepo/web/a${tab}b.test.ts"
  git init -q "$trepo"
  # Through the analyzer: exit 1, exact last stderr line
  local want_line
  want_line="ac-coverage-analyzer.sh: building the list of test names failed: cannot read the test names of b.test.ts${tab}web/a${tab}b.test.ts (exit 1)"
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$trepo" --stack ts-dev
  [ "$RNB_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$RNB_RC" >&2; return 1; }
  local got_line
  got_line="$(printf '%s' "$RNB_STDERR" | tail -1)"
  [ "$got_line" = "$want_line" ] || {
    printf 'stderr last line differs.\nwant: %s\ngot:  %s\n' "$(printf '%s' "$want_line" | cat -v)" "$(printf '%s' "$got_line" | cat -v)" >&2; return 1
  }
  # Through the collector: exact error_reason + BLOCKED
  local want_reason="analyzer exited with code 1: $want_line"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$trepo" --stack ts-dev \
    > /dev/null 2>&1 || true
  local got_reason
  got_reason="$(jq -r '.checks[0].error_reason' "$OUT/analysis-results.json")"
  [ "$got_reason" = "$want_reason" ] || {
    printf 'error_reason differs.\nwant: %s\ngot:  %s\n' "$(printf '%s' "$want_reason" | cat -v)" "$(printf '%s' "$got_reason" | cat -v)" >&2; return 1
  }
  resolve_is BLOCKED
}

@test "single stack: tab filename alongside normal file gives the same output as before" {
  # Known fault from before: the second file is listed as file "z.test.ts"
  # with identifier "web/X.test.ts"; its real content is never read. Kept
  # because one stack must not change (byte-identical to the base version).
  local tab
  tab="$(printf '\t')"
  local trepo="$TEST_TMP/tab-dedup"
  mkdir -p "$trepo/web"
  printf "test('hello', () => {})\n" > "$trepo/web/X.test.ts"
  printf "test('world', () => {})\n" > "$trepo/web/X.test.ts${tab}z.test.ts"
  git init -q "$trepo"
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$trepo" --stack ts-dev
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  printf '%s' "$RNB_STDOUT" > "$CHECK"
  local want='[{"file":"web/X.test.ts","identifier":"hello"},{"file":"z.test.ts","identifier":"web/X.test.ts"}]'
  local got
  got="$(jq -c '.unattributed_tests' "$CHECK")"
  [ "$got" = "$want" ] || {
    printf 'unattributed differs.\nwant: %s\ngot:  %s\n' "$want" "$got" >&2; return 1
  }
}

# ---- single stack (AC5) ----

@test "single stack: expected JSON shape" {
  # control — the exact JSON for a single-stack run, compared with jq -S
  write_map_json AC2 web/label.test.ts "label shows the total"
  run_no_bats "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$REPO" --stack ts-dev
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s\n' "$RNB_RC" >&2; return 1; }
  # Allow exactly the timeout-not-found note on stderr, only when timeout
  # is absent.
  if command -v timeout >/dev/null 2>&1; then
    [ -z "$RNB_STDERR" ] || { printf 'expected empty stderr, got: %s\n' "$RNB_STDERR" >&2; return 1; }
  else
    local _timeout_note="ac-coverage-analyzer.sh: timeout command not found; running find uncapped (bounded by --test-dir)"
    [ "$RNB_STDERR" = "$_timeout_note" ] || { printf 'expected timeout note only, got: %s\n' "$RNB_STDERR" >&2; return 1; }
  fi
  printf '%s' "$RNB_STDOUT" > "$CHECK"
  local actual
  actual="$(jq -S '.' "$CHECK")"
  # The expected JSON has no story key anywhere.
  local expected
  expected="$(jq -S -n '{
    name: "ac-coverage",
    status: "failed",
    findings: [
      {rule: "ac-coverage-AC1", severity: "warning", blocking: true, message: "Primary AC AC1 is NOT MET: 0 matching tests"}
    ],
    ac_results: [
      {ac_id: "AC1", matched: false, test_count: 0, status: "NOT MET"},
      {ac_id: "AC2", matched: true, test_count: 1, status: "MET"}
    ],
    unattributed_tests: []
  }')"
  [ "$actual" = "$expected" ] || {
    printf 'JSON mismatch.\nexpected:\n%s\ngot:\n%s\n' "$expected" "$actual" >&2; return 1
  }
}

# ---- timeout note ----

@test "single stack: timeout note on stderr when timeout absent" {
  # Build a PATH with links to needed tools but NOT timeout.
  local bin="$TEST_TMP/no-timeout-bin"
  mkdir -p "$bin"
  local tool p
  for tool in find jq grep sed awk cat tr cut head tail sort wc mktemp rm mkdir mv cp chmod git dirname basename; do
    p="$(type -P "$tool" 2>/dev/null)" || continue
    ln -sf "$p" "$bin/$tool"
  done
  ln -sf "$(type -P bash)" "$bin/bash"
  ln -sf "$(type -P env)" "$bin/env"
  # Verify no timeout in this PATH.
  PATH="$bin" command -v timeout >/dev/null 2>&1 && { printf 'timeout still found\n' >&2; return 1; }
  write_map_json AC2 web/label.test.ts "label shows the total"
  run_no_bats env PATH="$bin" "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$REPO" --stack ts-dev
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local _want="ac-coverage-analyzer.sh: timeout command not found; running find uncapped (bounded by --test-dir)"
  [ "$RNB_STDERR" = "$_want" ] || { printf 'expected timeout note, got: %s\n' "$RNB_STDERR" >&2; return 1; }
}

# ---- comma/semicolon in backtick span ----

@test "File List: comma in backtick span separates" {
  _fl_exact "span-comma" "$(printf '%s\n' '--stack' 'ts-dev' '--undecided' 'tests/run.sh')" \
    '- `tests/run.sh,web/b.test.ts`'
}

@test "File List: semicolon in backtick span separates" {
  _fl_exact "span-semi" "$(printf '%s\n' '--stack' 'ts-dev' '--stack' 'bash-dev')" \
    '- `tests/c.bats;web/b.test.ts`'
}

@test "File List: comma with brace groups in span" {
  # tests/run.sh,lib/{a,b}_test.rb names all three; whole-span expansions too
  _fl_exact "span-comma-brace" \
    "$(printf '%s\n' '--undecided' 'tests/run.sh,lib/a_test.rb' '--undecided' 'tests/run.sh,lib/b_test.rb' '--undecided' 'tests/run.sh' '--undecided' 'lib/a_test.rb' '--undecided' 'lib/b_test.rb')" \
    '- `tests/run.sh,lib/{a,b}_test.rb`'
  # test/a,b/c_test.dart keeps flutter-dev (whole span as stack)
  _fl_exact "span-comma-dir" "$(printf '%s\n' '--stack' 'flutter-dev' '--undecided' 'b/c_test.dart')" \
    '- `test/a,b/c_test.dart`'
}

@test "File List: comma span with doc and test files" {
  _fl_exact "span-comma-mixed" "$(printf '%s\n' '--stack' 'bash-dev' '--stack' 'ts-dev')" \
    '- `web/b.test.ts,docs/x.md tests/c.bats`'
}

# ---- undecided / map / pattern table ----

@test "print-stacks: undecided recorded in check with passed status" {
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$REPO" \
    --stack go-dev --stack ts-dev --undecided "lib/order_test.rb"
  jq -e '.checks[0].undecided_test_files == ["lib/order_test.rb"]' \
    "$OUT/analysis-results.json"
  jq -e '.checks[0].status == "passed"' \
    "$OUT/analysis-results.json" || {
    printf 'expected passed, got: %s\n' \
      "$(jq -r '.checks[0].status' "$OUT/analysis-results.json")" >&2; return 1
  }
}

@test "print-stacks: map file without test pattern named undecided" {
  local sfolder="$TEST_TMP/fl-mapnotest"
  local sstory="$sfolder/story.md"
  local smap="$sfolder/test-ac-map.json"
  mkdir -p "$sfolder"
  cat > "$sstory" <<STORY
---
key: "$KEY"
title: "t"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given a thing, when it is used, then it works.
STORY
  printf '{"entries": [{"ac": "AC1", "file": "tools/check.sh", "test": "mytest"}]}\n' > "$smap"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' '--undecided' 'tools/check.sh')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'mapnotest: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
}

@test "print-stacks: every stack pattern in _is_test_path" {
  local sfolder="$TEST_TMP/fl-allstacks"
  local sstory="$sfolder/story.md"
  mkdir -p "$sfolder"
  story_with "$sstory" \
    "- a.test.ts" "- a.test.tsx" "- a.test.js" "- a.test.jsx" \
    "- a.spec.ts" "- a.spec.tsx" "- a.spec.js" "- a.spec.jsx" \
    "- __tests__/a.ts" "- __tests__/a.tsx" "- __tests__/a.js" "- __tests__/a.jsx" \
    "- src/test/ATest.java" \
    "- test_a.py" "- a_test.py" \
    "- a_test.go" \
    "- test/a_test.dart" \
    "- ATests.swift" "- ATest.kt" \
    "- a.bats" \
    "- a_test.c" "- a_test.cpp"
  run_no_bats "$ANALYZER" --story-file "$sstory" --story-key "$KEY" --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'exit %s: %s\n' "$RNB_RC" "$RNB_STDERR" >&2; return 1; }
  local expected
  expected="$(printf '%s\n' \
    '--stack' 'ts-dev' \
    '--stack' 'java-dev' \
    '--stack' 'python-dev' \
    '--stack' 'go-dev' \
    '--stack' 'flutter-dev' \
    '--stack' 'mobile-dev' \
    '--stack' 'bash-dev' \
    '--stack' 'embedded-dev')"
  [ "$RNB_STDOUT" = "$expected" ] || {
    printf 'allstacks: expected:\n%s\ngot:\n%s\n' "$expected" "$RNB_STDOUT" >&2; return 1
  }
  # Angular patterns with --stack angular-dev must give only angular-dev.
  local ang_story="$sfolder/ang-story.md"
  story_with "$ang_story" \
    "- a.spec.ts" "- a.spec.js" "- a.test.ts" "- a.test.js"
  run_no_bats "$ANALYZER" --story-file "$ang_story" --story-key "$KEY" \
    --stack angular-dev --print-stacks
  [ "$RNB_RC" -eq 0 ] || { printf 'angular: exit %s\n' "$RNB_RC" >&2; return 1; }
  local ang_expected
  ang_expected="$(printf '%s\n' '--stack' 'angular-dev')"
  [ "$RNB_STDOUT" = "$ang_expected" ] || {
    printf 'angular: expected:\n%s\ngot:\n%s\n' "$ang_expected" "$RNB_STDOUT" >&2; return 1
  }
}

# ---- SKILL.md block tests ----

_block_setup() {
  _BLOCK_PROJ="$TEST_TMP/m2-$1"
  mkdir -p "$_BLOCK_PROJ/.gaia/state/review/qa-tests/$KEY" "$_BLOCK_PROJ/services/api" "$_BLOCK_PROJ/web"
  cp "$GO_DIR/add_test.go" "$_BLOCK_PROJ/services/api/"
  printf "test('label shows the total', () => {})\n" > "$_BLOCK_PROJ/web/label.test.ts"
  git init -q "$_BLOCK_PROJ"
  git -C "$_BLOCK_PROJ" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false add -A
  git -C "$_BLOCK_PROJ" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m init
  _BLOCK_SF="$_BLOCK_PROJ/artifacts/my-story"
  mkdir -p "$_BLOCK_SF"
  write_story_two_acs "$_BLOCK_SF/story.md"
  write_map_json AC1 services/api/add_test.go TestAddTwoNumbers \
    AC2 web/label.test.ts "label shows the total"
  cp "$MAP" "$_BLOCK_SF/test-ac-map.json"
  _BLOCK_RESULT="$_BLOCK_PROJ/.gaia/state/review/qa-tests/$KEY/analysis-results.json"
  jq -n --arg sk "$KEY" '{
    schema_version: "1.0", story_key: $sk, skill: "gaia-qa-tests",
    model: "test", model_temperature: 0,
    checks: [{name: "ac-coverage", status: "passed", findings: [],
      ac_results: [{ac_id: "AC1", matched: true, test_count: 1, status: "MET"},
                   {ac_id: "AC2", matched: true, test_count: 1, status: "MET"}],
      unattributed_tests: []}]
  }' > "$_BLOCK_RESULT"
  local _vrd
  _vrd="$("$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$_BLOCK_RESULT" --llm-findings "$TEST_TMP/llm.json" 2>&1 | tail -1)"
  [ "$_vrd" = "APPROVE" ] || { printf 'old result not APPROVE: %s\n' "$_vrd" >&2; return 1; }
  _BLOCK_SRC="$(awk '
    /Collector invocation/ { found = 1 }
    found && /^```bash/ { cap = 1; next }
    cap && /^```/ { exit }
    cap { print }
  ' "$SKILL_MD")"
  [ -n "$_BLOCK_SRC" ] || { printf 'could not extract bash block\n' >&2; return 1; }
}

_block_fill_and_run() {
  local _mn="$1" _pr="$2"; shift 2
  local _filled
  _filled="$(printf '%s\n' "$_BLOCK_SRC" | sed \
    -e "s|\.gaia/state/review/qa-tests/{story_key}|$_BLOCK_PROJ/.gaia/state/review/qa-tests/$KEY|g" \
    -e "s|{story_key}|$KEY|g" \
    -e "s|{story_file_path}|$_BLOCK_SF/story.md|g" \
    -e "s|{test_dir}|$_BLOCK_PROJ|g" \
    -e "s|{stack}|go-dev|g" \
    -e 's|\[--model {model}\]||g' \
    -e "s|{model}|test|g" \
    -e 's|\${CLAUDE_PLUGIN_ROOT}|'"$_pr"'|g' \
    "$@")"
  local _script="$TEST_TMP/m2-$_mn.sh"
  printf '#!/bin/bash\nset -u\n%s\n' "$_filled" > "$_script"
  chmod +x "$_script"
  _BLOCK_RC=0
  /bin/bash "$_script" > "$TEST_TMP/m2-$_mn.out" 2>"$TEST_TMP/m2-$_mn.err" || _BLOCK_RC=$?
}

@test "SKILL.md block: empty story file gives BLOCKED" {
  _block_setup "empty-sf"
  _block_fill_and_run "empty-sf" "$BATS_TEST_DIRNAME/.." -e "s|$_BLOCK_SF/story.md||g"
  [ "$_BLOCK_RC" -ne 0 ] || { printf 'expected non-zero exit\n' >&2; return 1; }
  local _vrd _vrc=0
  _vrd="$("$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$_BLOCK_RESULT" --llm-findings "$TEST_TMP/llm.json" 2>&1 | tail -1)" || _vrc=$?
  [ "$_vrd" = "BLOCKED" ] || { printf 'expected BLOCKED, got %s\n' "$_vrd" >&2; return 1; }
}

@test "SKILL.md block: malformed story key gives BLOCKED" {
  _block_setup "bad-key"
  _block_fill_and_run "bad-key" "$BATS_TEST_DIRNAME/.." -e "s|--story-key $KEY|--story-key not-a-key|g"
  [ "$_BLOCK_RC" -ne 0 ] || { printf 'expected non-zero exit\n' >&2; return 1; }
  local _vrd _vrc=0
  _vrd="$("$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$_BLOCK_RESULT" --llm-findings "$TEST_TMP/llm.json" 2>&1 | tail -1)" || _vrc=$?
  [ "$_vrd" = "BLOCKED" ] || { printf 'expected BLOCKED, got %s\n' "$_vrd" >&2; return 1; }
}

@test "SKILL.md block: collector not executable gives BLOCKED" {
  _block_setup "no-coll"
  local _copy="$TEST_TMP/m2-no-coll-plugin"
  mkdir -p "$_copy/skills/gaia-qa-tests/scripts"
  cp "$ANALYZER" "$_copy/skills/gaia-qa-tests/scripts/"
  cp "$COLLECTOR" "$_copy/skills/gaia-qa-tests/scripts/"
  chmod -x "$_copy/skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  _block_fill_and_run "no-coll" "$_copy"
  [ "$_BLOCK_RC" -ne 0 ] || { printf 'expected non-zero exit\n' >&2; return 1; }
  local _vrd _vrc=0
  _vrd="$("$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$_BLOCK_RESULT" --llm-findings "$TEST_TMP/llm.json" 2>&1 | tail -1)" || _vrc=$?
  [ "$_vrd" = "BLOCKED" ] || { printf 'expected BLOCKED, got %s\n' "$_vrd" >&2; return 1; }
}

@test "SKILL.md block: empty stack gives BLOCKED and names it" {
  _block_setup "empty-stack"
  _block_fill_and_run "empty-stack" "$BATS_TEST_DIRNAME/.." -e "s|go-dev||g"
  [ "$_BLOCK_RC" -ne 0 ] || { printf 'expected non-zero exit\n' >&2; return 1; }
  local _err
  _err="$(cat "$TEST_TMP/m2-empty-stack.err")"
  case "$_err" in *"unknown stack: "*) ;; *) printf 'stderr lacks "unknown stack: ": %s\n' "$_err" >&2; return 1;; esac
  local _reason
  _reason="$(jq -r '.checks[0].error_reason' "$_BLOCK_RESULT" 2>/dev/null)" || _reason=""
  case "$_reason" in *"unknown stack: "*) ;; *) printf 'error_reason lacks "unknown stack: ": %s\n' "$_reason" >&2; return 1;; esac
  local _vrd _vrc=0
  _vrd="$("$RESOLVER" --skill gaia-review-qa \
    --analysis-results "$_BLOCK_RESULT" --llm-findings "$TEST_TMP/llm.json" 2>&1 | tail -1)" || _vrc=$?
  [ "$_vrd" = "BLOCKED" ] || { printf 'expected BLOCKED, got %s\n' "$_vrd" >&2; return 1; }
}

@test "SKILL.md block: removal failure exits 1 without calling collector" {
  _block_setup "rm-fail"
  rm -f "$_BLOCK_RESULT"
  mkdir -p "$_BLOCK_RESULT"
  local _copy="$TEST_TMP/m2-rm-fail-plugin"
  mkdir -p "$_copy/skills/gaia-qa-tests/scripts"
  cp "$ANALYZER" "$_copy/skills/gaia-qa-tests/scripts/"
  local _marker="$TEST_TMP/m2-rm-fail-marker"
  printf '#!/usr/bin/env bash\ntouch "%s"\nexit 0\n' "$_marker" > "$_copy/skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  chmod +x "$_copy/skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  _block_fill_and_run "rm-fail" "$_copy"
  [ "$_BLOCK_RC" -eq 1 ] || { printf 'expected exit 1, got %s\n' "$_BLOCK_RC" >&2; return 1; }
  [ ! -e "$_marker" ] || { printf 'collector was called (marker exists)\n' >&2; return 1; }
  [ -d "$_BLOCK_RESULT" ] || { printf 'directory was replaced\n' >&2; return 1; }
  rm -rf "$_BLOCK_RESULT"
}

@test "SKILL.md block: page states the three rules" {
  grep -qF 'When the block ends with a non-zero exit code, the verdict is BLOCKED.' "$SKILL_MD" || {
    printf 'missing: When the block ends with a non-zero exit code, the verdict is BLOCKED.\n' >&2; return 1; }
  grep -qF 'The resolver gives the same answer from the errored or missing result; if it gives another one, a file of an earlier run is in the way: do not use its answer.' "$SKILL_MD" || {
    printf 'missing: The resolver gives the same answer...\n' >&2; return 1; }
  grep -qF '(one exception, and only towards BLOCKED: the collector block of Phase 3A ended with a non-zero exit code)' "$SKILL_MD" || {
    printf 'missing: one exception clause\n' >&2; return 1; }
}

@test "SKILL.md mentions no File List note in report" {
  grep -qF 'The report repeats the note "no File List section in the story" when the collector prints it.' "$SKILL_MD" || {
    printf 'SKILL.md does not mention the no-File-List note\n' >&2; return 1
  }
}

@test "SKILL.md block: page states verdict exception" {
  grep -qF 'One exception, and only towards BLOCKED: when the collector block of Phase 3A ended with a non-zero exit code, the verdict is BLOCKED (Review Gate: FAILED), whatever the resolver prints.' "$SKILL_MD" || {
    printf 'missing: verdict exception sentence\n' >&2; return 1; }
  grep -qF '; only the exception above applies' "$SKILL_MD" || {
    printf 'missing: resolver authority exception clause\n' >&2; return 1; }
}

# ---- no skip, registration ----

@test "no skip command in this file" {
  # control — passes when no skip command is present
  local count
  count="$(grep -cE '^[[:space:]]*skip([[:space:]]|$)' "$BATS_TEST_FILENAME" || true)"
  [ "$count" -eq 0 ] || {
    printf 'found %s skip commands\n' "$count" >&2; return 1
  }
}

@test "registration: shard, manifest, macOS list, CI job" {
  local base="$BATS_TEST_DIRNAME/.."
  local fname="qa-tests-several-stacks.bats"
  local fpath="plugins/gaia/tests/$fname"
  grep -q "$fname" "$base/../../.github/bats-shard-assignments.tsv" || {
    printf '%s not in bats-shard-assignments.tsv\n' "$fname" >&2; return 1
  }
  grep -q "$fname" "$base/tests/component-manifest.tsv" || {
    printf '%s not in component-manifest.tsv\n' "$fname" >&2; return 1
  }
  grep -q "$fpath" "$base/../../.github/scripts/macos-bash32-tests.txt" || {
    printf '%s not in macos-bash32-tests.txt\n' "$fpath" >&2; return 1
  }
  # Must be in the macos-bash32-suites job specifically (echo group + bats).
  # Extract only that job: from "  macos-bash32-suites:" to the next
  # two-space-indented job name line.
  local ci="$base/../../.github/workflows/plugin-ci.yml"
  local job_body
  job_body="$(awk '
    /^  macos-bash32-suites:/ { found = 1; next }
    found && /^  [a-zA-Z][a-zA-Z0-9_-]*:/ { exit }
    found { print }
  ' "$ci")"
  [ -n "$job_body" ] || {
    printf 'could not extract macos-bash32-suites job from plugin-ci.yml\n' >&2; return 1
  }
  case "$job_body" in *"echo \"::group::$fpath\""*)
    ;; *) printf 'group label %s not in macos-bash32-suites job\n' "$fpath" >&2; return 1;; esac
  case "$job_body" in *"bats $fpath"*)
    ;; *) printf 'bats %s not in macos-bash32-suites job\n' "$fpath" >&2; return 1;; esac
}
