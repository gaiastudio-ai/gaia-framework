#!/usr/bin/env bats
# e35-s3-phase2-execute-units.bats
#
# Supplementary public-function unit tests for NFR-052 coverage gate.
# Directly exercises the public functions added by E35-S3 in phase2-execute.sh:
#
#   - extract_frontmatter
#   - fm_value
#   - fm_nested_value
#   - _p2_line_problem
#   - _p2_yaml_problem
#   - _p2_read_lists
#   - sha256_of
#   - normalize_path
#
# Pattern: source function definitions via awk extraction, then call each
# function directly (same approach as e35-s2-approval-gate-units.bats).

load 'test_helper.bash'

setup() {
  common_setup
  # Isolate the semaphore state so tests never take real slots.
  export GAIA_STATE_DIR="$TEST_TMP/.gaia/state"
  mkdir -p "$GAIA_STATE_DIR"
}
teardown() { common_teardown; }

PHASE2_SH="$(cd "$BATS_TEST_DIRNAME/../skills/gaia-test-automate/scripts" && pwd)/phase2-execute.sh"

# ---------------------------------------------------------------------------
# Helper: extract function definitions from phase2-execute.sh
# ---------------------------------------------------------------------------

_load_phase2_functions() {
  # Source only the function definitions we need, not the global execution code.
  SCRIPT_NAME="phase2-execute.sh"

  # Stub out die/log/info so they don't cause side effects
  die()  { printf 'HALT: %s\n' "$*" >&2; return 1; }
  log()  { :; }
  info() { :; }

  # Extract function definitions by matching "name() {" at column 0.
  # Uses a brace-depth counter to handle nested braces correctly.
  eval "$(awk '
    /^(extract_frontmatter|fm_value|fm_nested_value|_p2_line_problem|_p2_yaml_problem|_p2_read_lists|sha256_of|normalize_path)\(\)/ {
      printing = 1
      depth = 0
    }
    printing {
      print
      # Count opening and closing braces (simple approximation)
      n = gsub(/{/, "{")
      c = gsub(/}/, "}")
      depth += n - c
      if (depth <= 0 && n + c > 0) { printing = 0 }
    }
  ' "$PHASE2_SH")"
}

# ---------------------------------------------------------------------------
# extract_frontmatter
# ---------------------------------------------------------------------------

@test "extract_frontmatter: extracts YAML between --- delimiters" {
  _load_phase2_functions
  local f="$TEST_TMP/plan.md"
  cat > "$f" <<'EOF'
---
key: value
nested:
  child: data
---

# Body text
EOF
  result="$(extract_frontmatter "$f")"
  [[ "$result" == *"key: value"* ]]
  [[ "$result" == *"child: data"* ]]
  [[ "$result" != *"Body text"* ]]
}

@test "extract_frontmatter: returns empty on missing frontmatter" {
  _load_phase2_functions
  local f="$TEST_TMP/nofront.md"
  printf '# Just a heading\n\nSome text.\n' > "$f"
  result="$(extract_frontmatter "$f")"
  [ -z "$result" ]
}

# ---------------------------------------------------------------------------
# fm_value
# ---------------------------------------------------------------------------

@test "fm_value: extracts simple unquoted value" {
  _load_phase2_functions
  local fm="plan_id: abc-123
phase: plan"
  result="$(fm_value "$fm" "plan_id")"
  [ "$result" = "abc-123" ]
}

@test "fm_value: extracts quoted value" {
  _load_phase2_functions
  local fm='plan_id: "uuid-456"
phase: "approved"'
  result="$(fm_value "$fm" "phase")"
  [ "$result" = "approved" ]
}

@test "fm_value: returns empty for missing key" {
  _load_phase2_functions
  local fm="plan_id: abc"
  result="$(fm_value "$fm" "nonexistent")"
  [ -z "$result" ]
}

# ---------------------------------------------------------------------------
# fm_nested_value
# ---------------------------------------------------------------------------

@test "fm_nested_value: extracts nested child value" {
  _load_phase2_functions
  local fm="approval:
  verdict: PASSED
  verdict_plan_id: plan-123"
  result="$(fm_nested_value "$fm" "approval" "verdict")"
  [ "$result" = "PASSED" ]
}

@test "fm_nested_value: extracts second child" {
  _load_phase2_functions
  local fm="approval:
  verdict: PASSED
  verdict_plan_id: plan-123"
  result="$(fm_nested_value "$fm" "approval" "verdict_plan_id")"
  [ "$result" = "plan-123" ]
}

@test "fm_nested_value: returns empty for wrong parent" {
  _load_phase2_functions
  local fm="approval:
  verdict: PASSED"
  result="$(fm_nested_value "$fm" "wrong_parent" "verdict")"
  [ -z "$result" ]
}

# ---------------------------------------------------------------------------
# _p2_read_lists (with _p2_yaml_problem)
# ---------------------------------------------------------------------------

# Helper: the lists of a plan file, as phase 2 reads them.
@test "_p2_line_problem: only the characters that YAML allows, in valid UTF-8" {
  _load_phase2_functions
  local c got place n=0
  # The first and last sign of each refused range, and every kind of broken UTF-8.
  for c in '\001' '\010' '\013' '\014' '\016' '\037' '\177' \
           '\302\200' '\302\204' '\302\205' '\302\206' '\302\237' \
           '\342\200\250' '\342\200\251' '\357\273\277' '\357\277\276' '\357\277\277' \
           '\355\240\200' '\355\277\277' \
           '\200' '\277' '\300\200' '\301\277' '\302' '\303\303\251' '\340\237\277' \
           '\342\202' '\342\202x' \
           '\360\217\277\277' '\360\237\230' '\364\220\200\200' \
           '\365\200\200\200' '\370\210\200\200\200' '\376' '\377'; do
    for place in "%blist: 1" "li%bst: 1" "list%b: 1" "a: 'x%b'" "# %b"; do
      n=$((n + 1))
      # shellcheck disable=SC2059
      got="$(printf -- "---\na: 1\n$place\n---\n" "$c" | _p2_line_problem)"
      [[ "$got" == "line 3 of the plan "* ]] || { echo "$c in '$place': '$got'"; return 1; }
    done
  done
  [ "$n" -eq 175 ]
  # Text in any language, and the signs next to the refused ones.
  for c in '\011' ' ' '~' '\302\240' '\303\251' '\337\277' '\340\240\200' \
           '\342\200\247' '\342\200\252' \
           '\355\237\277' '\356\200\200' '\357\273\276' '\357\277\200' '\357\277\275' \
           '\360\220\200\200' \
           '\360\237\230\200' '\364\217\277\277' \
           'عربي' '中文' 'हिन्दी' '한국어' 'Ünïcödé' '👩‍💻'; do
    got="$(printf -- '---\r\n%b: "%b"\n# %b\n---\n' "$c" "$c" "$c" | _p2_line_problem)"
    [ -z "$got" ] || { echo "$c is refused: $got"; return 1; }
  done
  # The text below the frontmatter is not checked.
  [ -z "$(printf -- '---\na: 1\n---\n\177\377\r\n' | _p2_line_problem)" ]
}

_lists_of() { _p2_read_lists "$(extract_frontmatter "$1")"; }

@test "_p2_read_lists: gives the same lists for one line and for a block list" {
  _load_phase2_functions
  local f="$TEST_TMP/plan.md" want='{"analyzed_sources":[{"path":"a, b.sh","sha256":"ab1"}],"proposed_tests":[{"test_file":"x[1].bats"},{"test_file":"y.bats"}]}'
  printf '%s\n' '---' 'analyzed_sources: [{"path":"a, b.sh","sha256":"ab1"}]' \
    'proposed_tests: [{"test_file":"x[1].bats"},{"test_file":"y.bats"}]' '---' > "$f"
  [ "$(_lists_of "$f")" = "$want" ]
  printf '%s\n' '---' 'proposed_tests:' '- test_file: x[1].bats # first' "- 'test_file': y.bats" \
    'analyzed_sources:' '  - path: "a, b.sh"' '    sha256: ab1' '---' '- test_file: body.bats' > "$f"
  [ "$(_lists_of "$f")" = "$want" ]
}

@test "_p2_read_lists: a missing or empty list is an empty list" {
  _load_phase2_functions
  local f="$TEST_TMP/plan.md" want='{"analyzed_sources":[],"proposed_tests":[]}' text
  for text in 'other: 1' 'proposed_tests: []' $'proposed_tests:\nanalyzed_sources: ~'; do
    printf -- '---\n%s\n---\n' "$text" > "$f"
    [ "$(_lists_of "$f")" = "$want" ]
  done
}

@test "_p2_read_lists: a tab in or beside a key name stops, a tab elsewhere changes nothing" {
  _load_phase2_functions
  die() { printf 'HALT: %s\n' "$*" >&2; exit 1; }
  local f="$TEST_TMP/plan.md" text n=0
  local want='{"analyzed_sources":[],"proposed_tests":[{"test_file":"a"},{"test_file":"b"}]}'
  while IFS= read -r text; do
    n=$((n + 1))
    printf -- '---\n# c\n%b\n---\n' "$text" > "$f"
    run _lists_of "$f"
    [ "$status" -eq 1 ] || { echo "$text: $output"; return 1; }
    [[ "$output" == *"line 3 of the plan holds a tab in or beside the key"* ]] \
      || { echo "$text: $output"; return 1; }
  done <<'FORMS'
proposed_\ttests: [{test_file: a}]
proposed_tests\t: [{test_file: a}]
proposed_tests \t : [{test_file: a}]
"proposed_tests\t": [{test_file: a}]
"proposed_tests\\t": [{test_file: a}]
'proposed\t_tests': [{test_file: a}]
"proposed_tests"\t: [{test_file: a}]
'it''s'\t: 1
é "x"\t: 1
proposed_tests: [{\ttest_file: a}]
proposed_tests: [{"n": 1,\t"test_file": a}]
proposed_tests: [{test_file\t: a}]
proposed_tests: [{"a\\"b"\t: 1, test_file: a}]
other: {a: {b\t: 1}}
? other\t
FORMS
  [ "$n" -eq 15 ]
  text='title:\t"a\t: b"\t# c\t: d\r\nnote: x\ty\r\n"q": '"'\tk\t: v'"'\t\ntext: |\n  t\t: 1\n'
  text="$text"'proposed_tests:\t[{"test_file":\t"a"},\t{"test_file":\t"b"\t}\t]\t'
  printf -- '---\r\n%b\n---\n' "$text" > "$f"
  run _lists_of "$f"
  [ "$output" = "$want" ] || { echo "$output"; return 1; }
}

@test "_p2_read_lists: a tag or an alias at any place stops, an anchor changes nothing" {
  _load_phase2_functions
  die() { printf 'HALT: %s\n' "$*" >&2; exit 1; }
  local f="$TEST_TMP/plan.md" mark place text n=0
  local want='{"analyzed_sources":[{"path":"s","sha256":"1a"}],"proposed_tests":[{"test_file":"a"},{"test_file":"b"}]}'
  # The places: name of a list, list, entry, field name, value; another key and value.
  local plan='@1@proposed_tests: @2@[@3@{@4@test_file: @5@a}, {test_file: b}]
@6@analyzed_sources: @7@[@8@{@9@path: @10@s, sha256: "1a"}]
@11@other: @12@text'
  for mark in '&m' '!x' '!' '!!null' '!!str' '!!map' '!!seq' '!<tag:yaml.org,2002:null>' '*q'; do
    for place in 1 2 3 4 5 6 7 8 9 10 11 12; do
      n=$((n + 1))
      text="${plan%%@"$place"@*}$mark ${plan#*@"$place"@}"
      text="$(printf '%s\n' "$text" | sed -e 's/@[0-9]*@//g')"
      if [ "$mark" = '*q' ]; then
        # An alias stands for the whole key or value.
        text="$(printf '%s\n' "$text" | sed -E 's/\*q (\[.*\]|\{[^}]*\}|[a-z_]+)/*q /')"
        text=$'store: &q x\n'"$text"
      fi
      printf -- '---\n%s\n---\n' "$text" > "$f"
      run _lists_of "$f"
      if [ "$mark" = '&m' ]; then
        [ "$output" = "$want" ] || { echo "$mark at $place: $output"; echo "$text"; return 1; }
      else
        [ "$status" -eq 1 ] || { echo "$mark at $place: read"; echo "$text"; return 1; }
        [[ "$output" == *"has a YAML tag"* || "$output" == *"uses a YAML alias"* ]] \
          || { echo "$mark at $place: $output"; echo "$text"; return 1; }
      fi
    done
  done
  [ "$n" -eq 108 ]
}

@test "_p2_read_lists: a merge key or a key twice stops at any depth and in any order" {
  _load_phase2_functions
  die() { printf 'HALT: %s\n' "$*" >&2; exit 1; }
  local f="$TEST_TMP/plan.md" want text n=0
  while IFS='|' read -r want text; do
    n=$((n + 1))
    printf -- '---\n%b\n---\n' "$text" > "$f"
    run _lists_of "$f"
    [ "$status" -eq 1 ] || { echo "read: $text"; return 1; }
    [[ "$output" == *"$want"* ]] || { echo "$text: $output"; return 1; }
  done <<'FORMS'
<< is a YAML merge key|<<: {proposed_tests: []}\nproposed_tests: [{test_file: a}]
<< is a YAML merge key|proposed_tests: [{test_file: a}]\n<<: [{proposed_tests: []}, {x: 1}]
<< is a YAML merge key|b: &b {proposed_tests: []}\nproposed_tests: [{test_file: a}]\n<<: *b
[0].<< is a YAML merge key|proposed_tests: [{<<: {test_file: b}, test_file: a}]
other[0].<< is a YAML merge key|other: [{<<: {a: 1}}]
proposed_tests[0].cases[1].n is there twice|proposed_tests: [{test_file: a, cases: [1, {n: 1, "n": 2}]}]
analyzed_sources[0].path is there twice|analyzed_sources: [{path: a, sha256: "1", 'path': b}]
proposed_tests is there twice|proposed_tests: [{test_file: a}]\nx: 1\nproposed_tests: []
a list or a map|? [proposed_tests]\n: [{test_file: a}]
a list or a map|? {proposed_tests: [{test_file: a}]}\n: 1
is empty|proposed_tests:\n: - test_file: a
a list or a map|other: {? {a: 1} : 2}
cannot be read as YAML|- proposed_tests: [{test_file: a}]
sha256 is not a text|analyzed_sources: [{path: a, sha256: 12}]
FORMS
  [ "$n" -eq 14 ]
}

@test "_p2_read_lists: a message shows no control characters of the plan" {
  _load_phase2_functions
  die() { printf 'HALT: %s\n' "$*" >&2; exit 1; }
  local f="$TEST_TMP/plan.md" want text n=0
  while IFS='|' read -r want text; do
    n=$((n + 1))
    printf -- '---\n%s\nproposed_tests: []\n---\n' "$text" > "$f"
    run _lists_of "$f"
    [ "$status" -eq 1 ] || { echo "read: $text"; return 1; }
    [[ "$output" == *"$want"* ]] || { echo "$text: $output"; return 1; }
    [ "${#lines[@]}" -eq 1 ] || { echo "$text: more than one line"; return 1; }
    [ -z "$(printf '%s' "$output" | LC_ALL=C tr -dc '\000-\037\177')" ] || { echo "$text: control character"; return 1; }
  done <<'FORMS'
a?[31mRED?HALT: FORGED? has a YAML tag (!x)|"a\e[31mRED\nHALT: FORGED\x9b": !x 1
a has a YAML tag (!x?[31mRED?HALT: FORGED?)|a: !x%1B%5B31mRED%0AHALT:%20FORGED%C2%9B 1
FORMS
  [ "$n" -eq 2 ]
}

# ---------------------------------------------------------------------------
# sha256_of
# ---------------------------------------------------------------------------

@test "sha256_of: a name that begins with a dash is a file, not an option or the input" {
  _load_phase2_functions
  mkdir -p "$TEST_TMP/dash"
  cd "$TEST_TMP/dash" || return 1
  local name
  for name in - -b --help; do
    printf 'text of %s\n' "$name" > "./$name"
    result="$(sha256_of "$name" </dev/null)"
    [ "${#result}" -eq 64 ] || { echo "$name: $result"; return 1; }
    [ "$result" = "$(sha256_of "$PWD/$name")" ] || { echo "$name: other hash"; return 1; }
  done
}

@test "sha256_of: returns correct hex digest" {
  _load_phase2_functions
  local f="$TEST_TMP/sha-test.txt"
  printf 'hello\n' > "$f"
  result="$(sha256_of "$f")"
  # Verify it is a 64-char hex string
  [ "${#result}" -eq 64 ]
  [[ "$result" =~ ^[a-f0-9]+$ ]]
}

@test "sha256_of: same content produces same hash" {
  _load_phase2_functions
  local f1="$TEST_TMP/sha1.txt"
  local f2="$TEST_TMP/sha2.txt"
  printf 'identical content\n' > "$f1"
  printf 'identical content\n' > "$f2"
  h1="$(sha256_of "$f1")"
  h2="$(sha256_of "$f2")"
  [ "$h1" = "$h2" ]
}

@test "sha256_of: different content produces different hash" {
  _load_phase2_functions
  local f1="$TEST_TMP/sha-a.txt"
  local f2="$TEST_TMP/sha-b.txt"
  printf 'content A\n' > "$f1"
  printf 'content B\n' > "$f2"
  h1="$(sha256_of "$f1")"
  h2="$(sha256_of "$f2")"
  [ "$h1" != "$h2" ]
}

# ---------------------------------------------------------------------------
# normalize_path
# ---------------------------------------------------------------------------

@test "normalize_path: resolves parent directory traversal" {
  _load_phase2_functions
  result="$(normalize_path "/a/b/c/../d")"
  [ "$result" = "/a/b/d" ]
}

@test "normalize_path: resolves multiple parent traversals" {
  _load_phase2_functions
  result="$(normalize_path "/a/b/c/../../d")"
  [ "$result" = "/a/d" ]
}

@test "normalize_path: removes dot segments" {
  _load_phase2_functions
  result="$(normalize_path "/a/./b/./c")"
  [ "$result" = "/a/b/c" ]
}

@test "normalize_path: handles deep traversal" {
  _load_phase2_functions
  result="$(normalize_path "/a/b/c/../../../etc/passwd")"
  [ "$result" = "/etc/passwd" ]
}

@test "normalize_path: handles root-level traversal" {
  _load_phase2_functions
  result="$(normalize_path "/a/../../../etc/passwd")"
  [ "$result" = "/etc/passwd" ]
}

@test "normalize_path: preserves clean absolute path" {
  _load_phase2_functions
  result="$(normalize_path "/usr/local/bin/tool")"
  [ "$result" = "/usr/local/bin/tool" ]
}

@test "normalize_path: a name with a bracket or star is no file pattern" {
  _load_phase2_functions
  mkdir -p "$TEST_TMP/here"
  cd "$TEST_TMP/here"
  : > d1
  result="$(normalize_path "/a/d[1]/*")"
  [ "$result" = "/a/d[1]/*" ]
}
