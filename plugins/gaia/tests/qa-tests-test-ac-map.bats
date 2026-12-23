#!/usr/bin/env bats
# qa-tests-test-ac-map.bats — the test-to-AC map of the QA Tests coverage
# analyzer.
#
# Published tests may not carry a story key, so the analyzer also takes
# coverage from test-ac-map.json next to story.md. An entry counts only when
# the analyzer's own discovery finds the file and the test name in it; an entry
# that does not match blocks, and a broken map blocks the whole check.

load 'test_helper.bash'

setup() {
  common_setup
  KEY="E$((900))-S$((77))"
  ANALYZER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/ac-coverage-analyzer.sh"
  COLLECTOR="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  RESOLVER="$SCRIPTS_DIR/verdict-resolver.sh"
  FOLDER="$TEST_TMP/artifacts/my-story"
  STORY="$FOLDER/story.md"
  MAP="$FOLDER/test-ac-map.json"
  # A git work tree of its own, so paths are relative to its root.
  REPO="$TEST_TMP/repo"
  TESTS="$REPO/pkg/tests"
  OUT="$TEST_TMP/out"
  CHECK="$TEST_TMP/check.json"
  mkdir -p "$FOLDER" "$TESTS" "$OUT"
  git init -q "$REPO"
  printf '{"findings":[]}\n' > "$TEST_TMP/llm.json"
  write_story "$STORY"
  write_test login.bats "login shows the dashboard"
  write_test logout.bats "logout ends the session"
}
teardown() { common_teardown; }

# --- helpers ---

write_story() {
  cat > "$1" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [ ] **AC1:** Given a known user, when they submit the form, then the start page opens.
- [x] **AC2:** Given an open session, when the user leaves, then the session is closed.
STORY
}

# write_test <file> <name>... — a bats file with one test per name.
write_test() {
  local file="$TESTS/$1" name
  shift
  : > "$file"
  for name in "$@"; do
    printf '@%s "%s" { true; }\n' "test" "$name" >> "$file"
  done
}

# write_map <ac> <file> <test> ... — one entry per three arguments.
write_map() {
  jq -n '[$ARGS.positional | range(0; length; 3) as $i
      | {ac: .[$i], file: .[$i + 1], test: .[$i + 2]}] | {entries: .}' \
    --args "$@" > "$MAP"
}

# analyze [story-file] — the check object goes to $CHECK.
analyze() {
  "$ANALYZER" --story-file "${1:-$STORY}" --story-key "$KEY" \
    --test-dir "$TESTS" --stack bash-dev > "$CHECK"
}

# ac_is <ac> <status> <test_count>
ac_is() {
  jq -e --arg ac "$1" --arg st "$2" --argjson n "$3" \
    '[.ac_results[] | select(.ac_id == $ac)]
      | length == 1 and .[0].status == $st and .[0].test_count == $n' "$CHECK"
}

# blocks_on <ac> <file> <test> — one blocking map finding names all three.
blocks_on() {
  jq -e --arg ac "$1" --arg f "$2" --arg t "$3" \
    '[.findings[] | select(.rule == "ac-coverage-map" and .blocking == true
        and (.message | contains($ac) and contains($f) and contains($t)))]
      | length == 1' "$CHECK"
}

map_findings() {
  jq '[.findings[] | select(.rule == "ac-coverage-map")] | length' "$CHECK"
}

# The whole path: collector, then resolver.
verdict_is() {
  run "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$TESTS" --stack bash-dev
  [ "$status" -eq 0 ]
  run "$RESOLVER" --analysis-results "$OUT/analysis-results.json" \
    --llm-findings "$TEST_TMP/llm.json"
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "$1" ]
}

# errored_with <text> — an errored check that names the map and the problem.
errored_with() {
  verdict_is BLOCKED
  jq -e --arg want "$1" '.checks[0].status == "errored"
    and (.checks[0].error_reason
      | contains("test-ac-map.json") and contains($want))' \
    "$OUT/analysis-results.json"
}

# --- without a map ---

@test "map: without a map, tests that carry no story key cover nothing" {
  analyze
  ac_is AC1 "NOT MET" 0
  ac_is AC2 "NOT MET" 0
  jq -e '.unattributed_tests | length == 2' "$CHECK"
  verdict_is REQUEST_CHANGES
}

# --- entries that match ---

@test "map: listed tests without a story key cover their criteria" {
  write_test login.bats "login shows the dashboard" "login is remembered" "not listed"
  write_map AC1 pkg/tests/login.bats "login shows the dashboard" \
    AC1 pkg/tests/login.bats "login is remembered" \
    AC2 pkg/tests/logout.bats "logout ends the session"
  analyze
  ac_is AC1 "MET" 2
  ac_is AC2 "MET" 1
  jq -e '.status == "passed" and .findings == []' "$CHECK"
  # Only the test that is not listed stays unattributed.
  jq -e '.unattributed_tests == [{"file":"pkg/tests/login.bats","identifier":"not listed"}]' "$CHECK"
  verdict_is APPROVE
}

@test "map: one test may cover several criteria, and only the listed ones" {
  write_test login.bats "AC2 login shows the dashboard"
  write_map AC1 pkg/tests/login.bats "AC2 login shows the dashboard"
  analyze
  ac_is AC1 "MET" 1
  ac_is AC2 "NOT MET" 0
  write_map AC1 pkg/tests/login.bats "AC2 login shows the dashboard" \
    AC2 pkg/tests/login.bats "AC2 login shows the dashboard"
  analyze
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
}

@test "map: backslashes and non-ASCII letters in a test name match exactly" {
  write_test login.bats 'path C:\temp\new für alle'
  write_map AC1 pkg/tests/login.bats 'path C:\temp\new für alle'
  analyze
  ac_is AC1 "MET" 1
  [ "$(map_findings)" -eq 0 ]
}

@test "map: a relative story path finds the map in the same folder" {
  write_map AC1 pkg/tests/login.bats "login shows the dashboard"
  (cd "$FOLDER" && analyze story.md)
  ac_is AC1 "MET" 1
}

@test "map: a test listed twice, or written twice in its file, counts once" {
  write_test login.bats "login shows the dashboard" "login shows the dashboard"
  write_map AC1 pkg/tests/login.bats "login shows the dashboard" \
    AC1 pkg/tests/login.bats "login shows the dashboard"
  analyze
  ac_is AC1 "MET" 1
}

# --- entries that do not match ---

@test "map: an entry whose file is not discovered blocks and covers nothing" {
  # The first file exists but is no test file; the second does not exist.
  printf '@%s "login shows the dashboard" { true; }\n' "test" > "$TESTS/notes.txt"
  write_map AC1 pkg/tests/notes.txt "login shows the dashboard" \
    AC2 pkg/tests/gone.bats "logout ends the session"
  analyze
  blocks_on AC1 pkg/tests/notes.txt "login shows the dashboard"
  blocks_on AC2 pkg/tests/gone.bats "logout ends the session"
  ac_is AC1 "NOT MET" 0
  ac_is AC2 "NOT MET" 0
  verdict_is REQUEST_CHANGES
}

@test "map: an entry whose test name is not in the file blocks and covers nothing" {
  # The name exists, but in the other file; part of a name is no match either.
  write_map AC1 pkg/tests/login.bats "logout ends the session" \
    AC2 pkg/tests/logout.bats "logout ends"
  analyze
  blocks_on AC1 pkg/tests/login.bats "logout ends the session"
  blocks_on AC2 pkg/tests/logout.bats "logout ends"
  ac_is AC1 "NOT MET" 0
  ac_is AC2 "NOT MET" 0
}

@test "map: an entry for an unknown criterion blocks even when all criteria are covered" {
  write_map AC1 pkg/tests/login.bats "login shows the dashboard" \
    AC2 pkg/tests/logout.bats "logout ends the session" \
    AC9 pkg/tests/login.bats "login shows the dashboard"
  analyze
  ac_is AC1 "MET" 1
  ac_is AC2 "MET" 1
  blocks_on AC9 pkg/tests/login.bats "login shows the dashboard"
  [ "$(map_findings)" -eq 1 ]
  jq -e '.status == "failed" and (.ac_results | length == 2)' "$CHECK"
  verdict_is REQUEST_CHANGES
}

# --- broken maps ---

@test "map: a file that is not one JSON object with an entries array blocks the check" {
  printf '{"entries": [' > "$MAP"
  errored_with "not valid JSON"
  : > "$MAP"
  errored_with "one JSON object"
  printf '{"entries": []}\n{"entries": []}\n' > "$MAP"
  errored_with "one JSON object"
  printf '[]\n' > "$MAP"
  errored_with "one JSON object"
  printf '{"tests": []}\n' > "$MAP"
  errored_with "entries array"
  printf '{"entries": {}}\n' > "$MAP"
  errored_with "entries array"
}

@test "map: an entry without a usable ac, file or test blocks the check" {
  local field
  for field in ac file test; do
    write_map AC1 pkg/tests/login.bats "login shows the dashboard" \
      AC2 pkg/tests/logout.bats "logout ends the session"
    cp "$MAP" "$TEST_TMP/good.json"
    jq --arg f "$field" 'del(.entries[1][$f])' "$TEST_TMP/good.json" > "$MAP"
    errored_with "entry 2 has no $field"
    jq --arg f "$field" '.entries[1][$f] = ""' "$TEST_TMP/good.json" > "$MAP"
    errored_with "entry 2 has no $field"
    jq --arg f "$field" '.entries[1][$f] = 5' "$TEST_TMP/good.json" > "$MAP"
    errored_with "entry 2 has no $field"
  done
  printf '{"entries": ["AC1"]}\n' > "$MAP"
  errored_with "entry 1 is not an object"
}

@test "map: a map that cannot be read is never taken as no map" {
  mkdir "$MAP"
  errored_with "cannot be read"
  rmdir "$MAP"
  ln -s "$TEST_TMP/nowhere.json" "$MAP"
  errored_with "cannot be read"
}

# --- together with the story key ---

@test "map: story-key attribution still counts next to map entries" {
  write_test "$KEY-login.bats" "AC1 login by key"
  write_map AC1 pkg/tests/login.bats "login shows the dashboard" \
    AC2 pkg/tests/logout.bats "logout ends the session"
  analyze
  ac_is AC1 "MET" 2
  ac_is AC2 "MET" 1
}

@test "map: a test found by both the story key and the map counts once" {
  write_test "$KEY-login.bats" "AC1 login by key"
  analyze
  ac_is AC1 "MET" 1
  write_map AC1 "pkg/tests/$KEY-login.bats" "AC1 login by key"
  analyze
  ac_is AC1 "MET" 1
}

# --- where the map is read from ---

@test "map: a map with no entries gives the same output as no map" {
  write_test "$KEY-login.bats" "AC1 login by key"
  analyze
  cp "$CHECK" "$TEST_TMP/without.json"
  printf '{"entries": []}\n' > "$MAP"
  analyze
  cmp "$TEST_TMP/without.json" "$CHECK"
}

@test "map: a story outside a story folder has no map" {
  write_story "$FOLDER/$KEY-my-story.md"
  analyze "$FOLDER/$KEY-my-story.md"
  cp "$CHECK" "$TEST_TMP/without.json"
  write_map AC1 pkg/tests/login.bats "login shows the dashboard"
  analyze "$FOLDER/$KEY-my-story.md"
  cmp "$TEST_TMP/without.json" "$CHECK"
  ac_is AC1 "NOT MET" 0
}

@test "map: a map in the test tree, the working directory or the plugin tree is ignored" {
  local plugin="$TEST_TMP/plugin/skills/qa/scripts"
  mkdir -p "$plugin"
  cp "$ANALYZER" "$plugin/ac-coverage-analyzer.sh"
  ANALYZER="$plugin/ac-coverage-analyzer.sh"
  analyze
  cp "$CHECK" "$TEST_TMP/without.json"
  write_map AC1 pkg/tests/login.bats "login shows the dashboard"
  cp "$MAP" "$TESTS/test-ac-map.json"
  cp "$MAP" "$REPO/test-ac-map.json"
  cp "$MAP" "$plugin/test-ac-map.json"
  cp "$MAP" "$TEST_TMP/plugin/test-ac-map.json"
  mv "$MAP" "$TEST_TMP/artifacts/test-ac-map.json"
  (cd "$REPO" && analyze)
  cmp "$TEST_TMP/without.json" "$CHECK"
  ac_is AC1 "NOT MET" 0
}
