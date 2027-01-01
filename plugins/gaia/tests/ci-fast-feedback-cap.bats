#!/usr/bin/env bats
# ci-fast-feedback-cap.bats — structural tests for the fast-feedback cost-based
# selection in plugin-ci.yml and the cost-select-tests.sh helper.  Ensures a
# future refactor cannot silently remove the guards that prevent timeout on
# large diffs.

load 'test_helper.bash'

setup() {
  common_setup
  PLUGIN_DIR="$( cd "$BATS_TEST_DIRNAME/.." && pwd )"
  REPO_ROOT="$( cd "$PLUGIN_DIR/../.." && pwd )"
  WORKFLOW="$REPO_ROOT/.github/workflows/plugin-ci.yml"
  COST_SELECT="$REPO_ROOT/.github/scripts/cost-select-tests.sh"
  REFRESH_SCRIPT="$REPO_ROOT/.github/scripts/refresh-bats-file-timing.sh"
  BASELINE="$REPO_ROOT/.github/bats-file-timing.tsv"
}

teardown() { common_teardown; }

# ---------------------------------------------------------------------------
# Workflow structural tests
# ---------------------------------------------------------------------------

@test "plugin-ci.yml bats-fast-feedback skips when base branch is the release target" {
  [ -f "$WORKFLOW" ]
  grep -q 'PR_BASE_REF.*main\|main.*PR_BASE_REF' "$WORKFLOW"
  grep -q 'Skipped.*promotion' "$WORKFLOW"
}

@test "plugin-ci.yml bats-fast-feedback declares FAST_FEEDBACK_BUDGET_SECONDS env var" {
  [ -f "$WORKFLOW" ]
  grep -q 'FAST_FEEDBACK_BUDGET_SECONDS' "$WORKFLOW"
}

@test "plugin-ci.yml FAST_FEEDBACK_BUDGET_SECONDS default is at most 240" {
  [ -f "$WORKFLOW" ]
  local val
  val=$(grep 'FAST_FEEDBACK_BUDGET_SECONDS' "$WORKFLOW" \
    | head -1 | sed -E "s/.*FAST_FEEDBACK_BUDGET_SECONDS:[[:space:]]*['\"]?([0-9]+)['\"]?.*/\1/")
  [ -n "$val" ]
  [ "$val" -gt 0 ]
  [ "$val" -le 240 ]
}

@test "plugin-ci.yml bats-fast-feedback calls cost-select-tests.sh" {
  [ -f "$WORKFLOW" ]
  grep -q 'cost-select-tests\.sh' "$WORKFLOW"
}

@test "plugin-ci.yml bats-fast-feedback references the timing baseline" {
  [ -f "$WORKFLOW" ]
  grep -q 'bats-file-timing\.tsv' "$WORKFLOW"
}

@test "plugin-ci.yml path triggers include the timing baseline" {
  [ -f "$WORKFLOW" ]
  grep -q "bats-file-timing.tsv" "$WORKFLOW"
}

# ---------------------------------------------------------------------------
# Baseline file structural tests
# ---------------------------------------------------------------------------

@test "committed baseline bats-file-timing.tsv exists and has a header" {
  [ -f "$BASELINE" ]
  local header
  header=$(head -1 "$BASELINE")
  [[ "$header" == '#file'* ]]
  [[ "$header" == *wall_seconds* ]]
}

@test "committed baseline has data rows with numeric wall_seconds" {
  [ -f "$BASELINE" ]
  local data_lines
  data_lines=$(tail -n +2 "$BASELINE" | wc -l | tr -d ' ')
  [ "$data_lines" -gt 0 ]
  local first_secs
  first_secs=$(sed -n '2p' "$BASELINE" | cut -f2)
  [[ "$first_secs" =~ ^[0-9]+$ ]]
}

# ---------------------------------------------------------------------------
# cost-select-tests.sh functional tests
# ---------------------------------------------------------------------------

@test "cost-select: selects all files when total cost is within budget" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'a.bats\t10\n' >> "$tmpbl"
  printf 'b.bats\t20\n' >> "$tmpbl"
  printf 'c.bats\t30\n' >> "$tmpbl"

  local result
  result=$(printf 'plugins/gaia/tests/a.bats\nplugins/gaia/tests/b.bats\nplugins/gaia/tests/c.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 100 2>/dev/null)
  rm -f "$tmpbl"

  local count
  count=$(wc -l <<< "$result" | tr -d ' ')
  [ "$count" -eq 3 ]
}

@test "cost-select: drops expensive files that exceed the budget" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'cheap.bats\t5\n' >> "$tmpbl"
  printf 'medium.bats\t15\n' >> "$tmpbl"
  printf 'expensive.bats\t200\n' >> "$tmpbl"

  local result
  result=$(printf 'plugins/gaia/tests/cheap.bats\nplugins/gaia/tests/medium.bats\nplugins/gaia/tests/expensive.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 25 2>/dev/null)
  rm -f "$tmpbl"

  grep -q 'cheap.bats' <<< "$result"
  grep -q 'medium.bats' <<< "$result"
  ! grep -q 'expensive.bats' <<< "$result"
}

@test "cost-select: unknown files get fallback estimate (median, floor 4s)" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'known1.bats\t2\n' >> "$tmpbl"
  printf 'known2.bats\t6\n' >> "$tmpbl"
  printf 'known3.bats\t10\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  printf 'plugins/gaia/tests/unknown.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 100 2>"$stderr_out" >/dev/null
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  grep -q 'FALLBACK: 6s' <<< "$log"
}

@test "cost-select: fallback has a floor of 4s when median is lower" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'fast1.bats\t1\n' >> "$tmpbl"
  printf 'fast2.bats\t2\n' >> "$tmpbl"
  printf 'fast3.bats\t1\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  printf 'plugins/gaia/tests/unknown.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 100 2>"$stderr_out" >/dev/null
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  grep -q 'FALLBACK: 4s' <<< "$log"
}

@test "cost-select: missing baseline exits 0 with notice" {
  [ -x "$COST_SELECT" ]
  local result stderr_out
  stderr_out="$(mktemp)"
  result=$(printf 'test.bats\n' | bash "$COST_SELECT" "/nonexistent/baseline.tsv" 240 2>"$stderr_out")
  local rc=$?
  local log
  log=$(cat "$stderr_out")
  rm -f "$stderr_out"

  [ "$rc" -eq 0 ]
  [ -z "$result" ]
  grep -q 'timing baseline unavailable' <<< "$log"
}

@test "cost-select: zero-fit exits 0 with notice" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'huge.bats\t500\n' >> "$tmpbl"

  local result stderr_out
  stderr_out="$(mktemp)"
  result=$(printf 'plugins/gaia/tests/huge.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 240 2>"$stderr_out")
  local rc=$?
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  [ "$rc" -eq 0 ]
  [ -z "$result" ]
  grep -q 'no files fit' <<< "$log"
}

@test "cost-select: file exactly at budget is included" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'exact.bats\t240\n' >> "$tmpbl"

  local result
  result=$(printf 'plugins/gaia/tests/exact.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 240 2>/dev/null)
  rm -f "$tmpbl"

  grep -q 'exact.bats' <<< "$result"
}

@test "cost-select: empty candidates produce no output" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"

  local result
  result=$(printf '' | bash "$COST_SELECT" "$tmpbl" 240 2>/dev/null)
  rm -f "$tmpbl"

  [ -z "$result" ]
}

@test "cost-select: logs include/drop counts and fallback on stderr" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'a.bats\t100\n' >> "$tmpbl"
  printf 'b.bats\t100\n' >> "$tmpbl"
  printf 'c.bats\t100\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  printf 'plugins/gaia/tests/a.bats\nplugins/gaia/tests/b.bats\nplugins/gaia/tests/c.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 200 2>"$stderr_out" >/dev/null
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  grep -q 'SELECTED:' <<< "$log"
  grep -q 'DROPPED:' <<< "$log"
  grep -q 'FALLBACK:' <<< "$log"
}

@test "cost-select: empty baseline (header only) assigns fallback to all candidates" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  result=$(printf 'plugins/gaia/tests/new1.bats\nplugins/gaia/tests/new2.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 100 2>"$stderr_out")
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  local count
  count=$(grep -c '.bats' <<< "$result")
  [ "$count" -eq 2 ]
  grep -q 'FALLBACK: 4s' <<< "$log"
}

@test "cost-select: ascending sort selects cheapest files first" {
  # Mutant: if sort were descending (-k1,1nr), the expensive file would be
  # picked first, and the two cheap ones would be dropped.  Ascending order
  # should select a.bats (5) + b.bats (10) = 15 <= 35, dropping c.bats (30).
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'a.bats\t5\n' >> "$tmpbl"
  printf 'b.bats\t10\n' >> "$tmpbl"
  printf 'c.bats\t30\n' >> "$tmpbl"

  local result stderr_out
  stderr_out="$(mktemp)"
  result=$(printf 'plugins/gaia/tests/a.bats\nplugins/gaia/tests/b.bats\nplugins/gaia/tests/c.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 35 2>"$stderr_out")
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  # a.bats and b.bats must be included (ascending picks cheapest first).
  grep -q 'a.bats' <<< "$result"
  grep -q 'b.bats' <<< "$result"
  # c.bats must be dropped (5+10+30=45 > 35).
  ! grep -q 'c.bats' <<< "$result"
  # Report confirms 2 included, 1 dropped.
  grep -q 'SELECTED: 2' <<< "$log"
  grep -q 'DROPPED: 1' <<< "$log"
}

# ---------------------------------------------------------------------------
# Security: numeric validation prevents bash arithmetic injection
# ---------------------------------------------------------------------------

@test "cost-select: injection payload in baseline wall_seconds does not execute" {
  [ -x "$COST_SELECT" ]
  local tmpbl marker
  tmpbl="$(mktemp)"
  marker="$(mktemp -u)"  # path only, file must NOT be created

  # Craft a baseline with a bash arithmetic injection payload.
  # The pattern x[$(cmd)] triggers command substitution inside $((...))
  # when the variable x exists in scope.
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'safe.bats\t5\n' >> "$tmpbl"
  printf 'evil.bats\tx[$(touch %s)]\n' "$marker" >> "$tmpbl"

  local result stderr_out
  stderr_out="$(mktemp)"
  result=$(printf 'plugins/gaia/tests/safe.bats\nplugins/gaia/tests/evil.bats\n' \
    | x=0 bash "$COST_SELECT" "$tmpbl" 240 2>"$stderr_out") || true
  rm -f "$tmpbl" "$stderr_out"

  # The marker file must NOT exist — the injection must not have fired.
  [ ! -f "$marker" ]
  # safe.bats should still be selected (the script should not crash).
  grep -q 'safe.bats' <<< "$result"
}

@test "cost-select: negative wall_seconds treated as fallback (not budget bypass)" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'neg.bats\t-100\n' >> "$tmpbl"
  printf 'ok1.bats\t3\n' >> "$tmpbl"
  printf 'ok2.bats\t3\n' >> "$tmpbl"
  printf 'ok3.bats\t3\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  # Budget is 10.  The three valid entries have median=3 < 4, so fallback=4.
  # neg.bats gets fallback=4.  4+3+3+3=13 > 10, so not all four fit.
  # A negative cost (-100) would have allowed all four (budget bypass).
  result=$(printf 'plugins/gaia/tests/neg.bats\nplugins/gaia/tests/ok1.bats\nplugins/gaia/tests/ok2.bats\nplugins/gaia/tests/ok3.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 10 2>"$stderr_out")
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  # Not all four should be selected (neg.bats with fallback=4 makes
  # the total exceed 10).
  local selected
  selected=$(grep -c '.bats' <<< "$result" || true)
  [ "$selected" -lt 4 ]
  # The report must show at least one dropped file.
  grep -q 'DROPPED: [1-9]' <<< "$log"
}

@test "cost-select: non-numeric wall_seconds treated as fallback" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'alpha.bats\tabc\n' >> "$tmpbl"
  printf 'float.bats\t3.14\n' >> "$tmpbl"
  printf 'expr.bats\t1+1\n' >> "$tmpbl"
  printf 'normal.bats\t5\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  result=$(printf 'plugins/gaia/tests/alpha.bats\nplugins/gaia/tests/float.bats\nplugins/gaia/tests/expr.bats\nplugins/gaia/tests/normal.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 240 2>"$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  # All four should be selected (non-numeric ones get fallback=4,
  # normal gets 5; total = 4+4+4+5 = 17 < 240).
  local count
  count=$(grep -c '.bats' <<< "$result")
  [ "$count" -eq 4 ]
}

@test "cost-select: oversize wall_seconds value does not wrap or bypass budget" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'big.bats\t999999999\n' >> "$tmpbl"
  printf 'small.bats\t1\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  result=$(printf 'plugins/gaia/tests/big.bats\nplugins/gaia/tests/small.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 240 2>"$stderr_out")
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  # small.bats (1s) fits, big.bats (999999999s) does not.
  grep -q 'small.bats' <<< "$result"
  ! grep -q 'big.bats' <<< "$result"
  # The dropped count should include big.bats.
  grep -q 'DROPPED: 1' <<< "$log"
}

@test "cost-select: invalid budget exits 0 with notice" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'a.bats\t5\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  result=$(printf 'plugins/gaia/tests/a.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 'abc' 2>"$stderr_out")
  local rc=$?
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  [ "$rc" -eq 0 ]
  [ -z "$result" ]
  grep -q 'invalid budget' <<< "$log"
}

@test "cost-select: zero budget exits 0 with notice" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'a.bats\t5\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  result=$(printf 'plugins/gaia/tests/a.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 0 2>"$stderr_out")
  local rc=$?
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  [ "$rc" -eq 0 ]
  [ -z "$result" ]
  grep -q 'invalid budget' <<< "$log"
}

@test "cost-select: negative budget exits 0 with notice" {
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'a.bats\t5\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  local result
  result=$(printf 'plugins/gaia/tests/a.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" '-10' 2>"$stderr_out")
  local rc=$?
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  [ "$rc" -eq 0 ]
  [ -z "$result" ]
  grep -q 'invalid budget' <<< "$log"
}

# ---------------------------------------------------------------------------
# Generator script structural tests
# ---------------------------------------------------------------------------

@test "cost-select: fallback is median not mean (asymmetric distribution)" {
  # Fixture: wall_seconds 2, 3, 40.  Median = 3, mean = 15.
  # A median->mean mutant would produce fallback=15; median gives 4 (floor).
  [ -x "$COST_SELECT" ]
  local tmpbl
  tmpbl="$(mktemp)"
  printf '#file\twall_seconds\n' > "$tmpbl"
  printf 'fast.bats\t2\n' >> "$tmpbl"
  printf 'mid.bats\t3\n' >> "$tmpbl"
  printf 'slow.bats\t40\n' >> "$tmpbl"

  local stderr_out
  stderr_out="$(mktemp)"
  printf 'plugins/gaia/tests/unknown.bats\n' \
    | bash "$COST_SELECT" "$tmpbl" 100 2>"$stderr_out" >/dev/null
  local log
  log=$(cat "$stderr_out")
  rm -f "$tmpbl" "$stderr_out"

  # Median of [2,3,40] = 3, but floor is 4.  Fallback must be 4, not 15.
  grep -q 'FALLBACK: 4s' <<< "$log"
}

# ---------------------------------------------------------------------------
# Generator script tests
# ---------------------------------------------------------------------------

@test "refresh-bats-file-timing.sh exists and is executable" {
  [ -x "$REFRESH_SCRIPT" ]
}

@test "refresh-bats-file-timing.sh prints usage on missing argument" {
  local output
  output=$(bash "$REFRESH_SCRIPT" 2>&1 || true)
  grep -qi 'usage' <<< "$output"
}

@test "refresh-bats-file-timing.sh no --repo flag does not fail under bash 3.2 set -u" {
  local output
  output=$(/bin/bash "$REFRESH_SCRIPT" 99999 2>&1 || true)
  ! grep -qi 'unbound variable' <<< "$output"
}

# The script works on the repository it lies in, so the tests give it a small one.
_refresh_repo() {
  # Args: "file<TAB>time" lines of the old table.
  FAKE="$TEST_TMP/repo"
  mkdir -p "$FAKE/.github/scripts" "$FAKE/plugins/gaia/tests" "$FAKE/run"
  cp "$REPO_ROOT"/.github/scripts/*.sh "$FAKE/.github/scripts/"
  REFRESH="$FAKE/.github/scripts/refresh-bats-file-timing.sh"
  TABLE="$FAKE/.github/bats-file-timing.tsv"
  printf '#file\twall_seconds\n' > "$TABLE"
  local row
  for row in "$@"; do printf '%s\n' "$row" >> "$TABLE"; done
}

_test_files() {
  local f
  for f in "$@"; do : > "$FAKE/plugins/gaia/tests/$f"; done
}

_shard_result() {
  # Args: run folder, shard, "file<TAB>tests<TAB>time" lines.
  local dir="$FAKE/$1/shard-$2-timing" out
  out="$dir/shard-$2-per-file-timing.tsv"
  mkdir -p "$dir"
  shift 2
  printf 'file\ttests\twall_seconds\n' > "$out"
  local row
  for row in "$@"; do printf '%b\n' "$row" >> "$out"; done
}

@test "refresh-bats-file-timing.sh merges shards keeping max wall_seconds (column 3)" {
  # a.bats and b.bats are in both results with different times. The merge must
  # keep the longer one, whichever comes first, reading column 3 (wall_seconds)
  # and not column 2 (tests).
  _refresh_repo
  _test_files a.bats b.bats c.bats
  _shard_result run 1 'a.bats\t10\t5' 'b.bats\t20\t8'
  _shard_result run 2 'a.bats\t8\t12' 'b.bats\t20\t6' 'c.bats\t15\t3'
  bash "$REFRESH" --local-dir "$FAKE/run" --output "$TEST_TMP/out"
  [ "$(cat "$TEST_TMP/out")" = "#file	wall_seconds
a.bats	12
b.bats	8
c.bats	3" ]
}

@test "refresh-bats-file-timing.sh keeps and names the files a run did not measure" {
  # Shard 2 of the run was cancelled and left no result.
  _refresh_repo "a.bats	10" "kept.bats	77" "also-kept.bats	8"
  _test_files a.bats kept.bats also-kept.bats
  _shard_result run 1 'a.bats\t4\t15'
  run bash "$REFRESH" --local-dir "$FAKE/run"
  [ "$status" -eq 0 ]
  [ "$(cat "$TABLE")" = "#file	wall_seconds
a.bats	15
also-kept.bats	8
kept.bats	77" ]
  grep -F 'kept.bats' <<< "$output"
  grep -F 'also-kept.bats' <<< "$output"
  grep -E '(^|[^0-9])2 file' <<< "$output"
}

@test "refresh-bats-file-timing.sh removes and names a file that no longer exists" {
  _refresh_repo "a.bats	10" "deleted.bats	77"
  _test_files a.bats
  _shard_result run 1 'a.bats\t4\t15' 'other-branch.bats\t4\t9'
  run bash "$REFRESH" --local-dir "$FAKE/run"
  [ "$status" -eq 0 ]
  [ "$(cat "$TABLE")" = "#file	wall_seconds
a.bats	15" ]
  grep -F 'deleted.bats' <<< "$output"
  grep -F 'other-branch.bats' <<< "$output"
}

@test "refresh-bats-file-timing.sh names a file that has no time after the run" {
  _refresh_repo "a.bats	10"
  _test_files a.bats nowhere.bats
  _shard_result run 1 'a.bats\t4\t15'
  run bash "$REFRESH" --local-dir "$FAKE/run"
  [ "$status" -eq 0 ]
  grep -F -- '--measure nowhere.bats' <<< "$output"
}

@test "refresh-bats-file-timing.sh refuses a result in another form and writes nothing" {
  _refresh_repo "a.bats	10" "b.bats	20"
  _test_files a.bats b.bats
  local line before
  before="$(cat "$TABLE")"
  for line in 'b.bats\t4\t9\r' 'b.bats 4 9' 'b.bats\t9' 'b.bats\t4\t9\t0' 'b.bats\t4\t0' \
              'b.bats\t4\t1.5' 'b.bats\tx\t9' 'b.bats\t4\t99999999999999999999' ''; do
    _shard_result run 1 'a.bats\t4\t15' "$line"
    run bash "$REFRESH" --local-dir "$FAKE/run"
    if [ "$status" -eq 0 ]; then
      printf 'accepted the line "%s"\n' "$line" >&2
      return 1
    fi
    grep -F 'line 3' <<< "$output"
    [ "$(cat "$TABLE")" = "$before" ]
  done
}

@test "refresh-bats-file-timing.sh refuses a broken old line that would stay" {
  _refresh_repo "a.bats	10" "b.bats 20"
  _test_files a.bats b.bats
  _shard_result run 1 'a.bats\t4\t15'
  local before
  before="$(cat "$TABLE")"
  run bash "$REFRESH" --local-dir "$FAKE/run"
  [ "$status" -ne 0 ]
  grep -F 'b.bats 20' <<< "$output"
  [ "$(cat "$TABLE")" = "$before" ]
  # The same line does no harm when the run brings a new time for its file.
  _shard_result run 2 'b.bats\t4\t9'
  bash "$REFRESH" --local-dir "$FAKE/run"
  grep -qx 'b.bats	9' "$TABLE"
}

@test "refresh-bats-file-timing.sh takes the middle time of several runs" {
  _refresh_repo "a.bats	10"
  _test_files a.bats b.bats
  _shard_result run1 1 'a.bats\t4\t15' 'b.bats\t4\t5'
  _shard_result run2 1 'a.bats\t4\t90' 'b.bats\t4\t7'
  _shard_result run3 1 'a.bats\t4\t20'
  bash "$REFRESH" --local-dir "$FAKE/run1" --local-dir "$FAKE/run2" --local-dir "$FAKE/run3"
  # Of two times the longer one counts.
  [ "$(cat "$TABLE")" = "#file	wall_seconds
a.bats	20
b.bats	7" ]
}

@test "refresh-bats-file-timing.sh skips header rows from input TSVs" {
  # Two results, each with a header: the table must have exactly one header
  # row and no "file" or "tests" data rows.
  _refresh_repo
  _test_files x.bats y.bats
  _shard_result run 1 'x.bats\t5\t2'
  _shard_result run 2 'y.bats\t3\t7'
  bash "$REFRESH" --local-dir "$FAKE/run" --output "$TEST_TMP/out"
  [ "$(grep -c '^#file' "$TEST_TMP/out")" -eq 1 ]
  [ "$(tail -n +2 "$TEST_TMP/out" | wc -l | tr -d ' ')" -eq 2 ]
}
