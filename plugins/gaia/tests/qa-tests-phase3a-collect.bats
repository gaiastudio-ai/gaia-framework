#!/usr/bin/env bats
# qa-tests-phase3a-collect.bats — the QA Tests collector on a large test tree
# and on its failure paths.
#
# The collector must hand the analyzer output to jq through a file, because one
# command-line argument is capped (128 KB on Linux). Whatever goes wrong once
# the output directory is known, analysis-results.json must hold an errored
# check, so the resolver returns BLOCKED and never reads an empty, partial or
# leftover file.

load 'test_helper.bash'

setup() {
  common_setup
  KEY="E$((900))-S$((77))"
  COLLECT_DIR="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts"
  COLLECTOR="$COLLECT_DIR/phase3a-collect.sh"
  RESOLVER="$SCRIPTS_DIR/verdict-resolver.sh"
  SCHEMA="$BATS_TEST_DIRNAME/../schemas/analysis-results.schema.json"
  OUT="$TEST_TMP/out"
  RESULT="$OUT/analysis-results.json"
  STORY="$TEST_TMP/story.md"
  STUBS="$TEST_TMP/stubs"
  REAL_JQ="$(command -v jq)"
  REAL_MV="$(command -v mv)"
  export REAL_JQ REAL_MV
  # A private TMPDIR, so leftovers of the collector are visible.
  mkdir -p "$OUT" "$STUBS" "$TEST_TMP/tests" "$TEST_TMP/tmpdir"
  export TMPDIR="$TEST_TMP/tmpdir"
  printf '{"findings":[]}\n' > "$TEST_TMP/llm.json"
  cat > "$STORY" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [ ] **AC1:** Given a user, when they login, then they see the dashboard.
STORY
}
teardown() { common_teardown; }

# --- helpers ---

collect() {
  run "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$TEST_TMP/tests" --stack bash-dev
}

# Same, with the stub directory first on PATH.
collect_with_stubs() {
  run env PATH="$STUBS:$PATH" "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$TEST_TMP/tests" --stack bash-dev
}

# Put a copy of the collector next to an analyzer whose body is read from stdin.
use_stub_analyzer() {
  mkdir -p "$TEST_TMP/bin"
  cp "$COLLECT_DIR/phase3a-collect.sh" "$TEST_TMP/bin/phase3a-collect.sh"
  { printf '#!/usr/bin/env bash\n'; cat; } > "$TEST_TMP/bin/ac-coverage-analyzer.sh"
  chmod +x "$TEST_TMP/bin/phase3a-collect.sh" "$TEST_TMP/bin/ac-coverage-analyzer.sh"
  COLLECTOR="$TEST_TMP/bin/phase3a-collect.sh"
}

use_passing_analyzer() {
  use_stub_analyzer <<'STUB'
printf '{"name":"ac-coverage","status":"passed","findings":[],"ac_results":[]}\n'
STUB
}

# Write an executable stub command, body on stdin.
stub_command() {
  { printf '#!/usr/bin/env bash\n'; cat; } > "$STUBS/$1"
  chmod +x "$STUBS/$1"
}

verdict_is() {
  run "$RESOLVER" --analysis-results "$RESULT" --llm-findings "$TEST_TMP/llm.json"
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "$1" ]
}

# The result conforms to the published schema. Without a validator backend
# (exit 3) the resolver's own structural check, run by every caller, decides.
schema_valid() {
  run bash -c '. "$1"; validate_artifact_schema "$2" "$3"' _ \
    "$SCRIPTS_DIR/lib/validate-artifact-schema.sh" "$SCHEMA" "$RESULT"
  [ "$status" -eq 0 ] || [ "$status" -eq 3 ]
}

# One errored ac-coverage check whose reason contains $1, and a BLOCKED verdict.
errored_because() {
  [ -s "$RESULT" ]
  jq -e --arg want "$1" '(.checks | length) == 1
    and .checks[0].name == "ac-coverage"
    and .checks[0].status == "errored"
    and (.checks[0].error_reason | contains($want))' "$RESULT"
  schema_valid
  verdict_is BLOCKED
}

no_leftovers() {
  [ "$(ls -A "$OUT")" = "analysis-results.json" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

# --- large test tree ---

@test "collector: a test tree of 1500 files with over 1 MB of analyzer output gives a complete, valid result" {
  # 1500 small files with 8 tests each. Over 1 MB, so it passes both the Linux
  # cap on one argument and the macOS cap on the whole command line.
  awk -v dir="$TEST_TMP/tests" 'BEGIN {
    for (f = 1; f <= 1500; f++) {
      out = sprintf("%s/module-%04d.bats", dir, f)
      for (t = 1; t <= 8; t++)
        printf "@%s \"module %04d handles generated input number %03d without losing any of the listed records\" { true; }\n", "test", f, t > out
      close(out)
    }
  }'
  printf '@%s "AC1 login shows the dashboard" { true; }\n' "test" > "$TEST_TMP/tests/$KEY.bats"

  "$COLLECT_DIR/ac-coverage-analyzer.sh" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$TEST_TMP/tests" --stack bash-dev > "$TEST_TMP/analyzer.json"
  [ "$(find "$TEST_TMP/tests" -name '*.bats' | wc -l)" -ge 1500 ]
  [ "$(wc -c < "$TEST_TMP/analyzer.json")" -gt 1048576 ]

  collect
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  jq -e --arg key "$KEY" '.schema_version == "1.0" and .story_key == $key
    and .skill == "gaia-qa-tests" and (.checks | length) == 1' "$RESULT"
  # Nothing is lost or changed on the way through.
  jq -S '.checks[0]' "$RESULT" > "$TEST_TMP/got.json"
  jq -S . "$TEST_TMP/analyzer.json" > "$TEST_TMP/want.json"
  cmp "$TEST_TMP/want.json" "$TEST_TMP/got.json"
  schema_valid
  verdict_is APPROVE
  no_leftovers
}

# --- the analyzer's list of test names ---
#
# The analyzer writes one line per test to a file and then sorts that file.
# Every failure of that step must stop the analyzer: exit 1, a message that
# names the step, no JSON. An incomplete list must never pass as complete.

ANALYZER_STEP="building the list of test names failed"

# Three test files with one marked test name each; the first covers AC1.
three_test_files() {
  local n
  printf '@%s "AC1 login shows the dashboard zz-marker" { true; }\n' "test" > "$TEST_TMP/tests/$KEY.bats"
  for n in 1 2; do
    printf '@%s "another case %s zz-marker" { true; }\n' "test" "$n" > "$TEST_TMP/tests/other-$n.bats"
  done
}

# Run the analyzer with the stubs first on PATH, stdout and stderr apart.
# $1: the stack, bash-dev by default.
analyze() {
  ANALYZE_RC=0
  PATH="$STUBS:$PATH" "$COLLECT_DIR/ac-coverage-analyzer.sh" --story-file "$STORY" \
    --story-key "$KEY" --test-dir "$TEST_TMP/tests" --stack "${1:-bash-dev}" \
    > "$TEST_TMP/stdout" 2> "$TEST_TMP/stderr" || ANALYZE_RC=$?
}

# One line per kind of test file of every stack: stack, path, a line that
# declares a test.
every_kind_of_test_file() {
  cat <<'KINDS'
ts-dev|lost.test.ts|it('keeps the record', f)
ts-dev|__tests__/lost.js|test('keeps the record', f)
angular-dev|lost.spec.ts|it('keeps the record', f)
java-dev|src/test/LostTest.java|public void testKeepsTheRecord() {}
python-dev|test_lost.py|def test_keeps_the_record():
go-dev|lost_test.go|func TestKeepsTheRecord(t *testing.T) {}
flutter-dev|test/lost_test.dart|test('keeps the record', f);
mobile-dev|LostTest.kt|fun testKeepsTheRecord() {}
mobile-dev|LostTests.swift|func testKeepsTheRecord() {}
bash-dev|lost.bats|@test "keeps the record" { true; }
embedded-dev|lost_test.c|void test_keeps_the_record(void) {}
KINDS
}

# only_test_file <path> <text> — an empty test tree with just this file.
only_test_file() {
  mv "$TEST_TMP/tests" "$(mktemp -d "$TEST_TMP/used-XXXXXX")/tests"
  mkdir -p "$(dirname "$TEST_TMP/tests/$1")"
  printf '%s\n' "$2" > "$TEST_TMP/tests/$1"
}

# A find that lists the test files and then makes $LOST unreadable. A file mode
# does not stop the root user, so the file goes: with LOST_BECOMES=directory a
# directory takes its place, which opens but cannot be read; otherwise nothing
# does.
stub_find_that_loses_a_file() {
  REAL_FIND="$(command -v find)"
  export REAL_FIND LOST LOST_BECOMES
  stub_command find <<'STUB'
"$REAL_FIND" "$@" || exit $?
if [ -f "$LOST" ]; then
  mv "$LOST" "$TEST_TMP/lost-file"
  [ "$LOST_BECOMES" != directory ] || mkdir "$LOST"
fi
STUB
}

# The analyzer stopped in that step, for the reason in $1.
analyzer_stopped_because() {
  cat "$TEST_TMP/stderr"
  [ "$ANALYZE_RC" -eq 1 ]
  [ ! -s "$TEST_TMP/stdout" ]
  grep -qF "$ANALYZER_STEP" "$TEST_TMP/stderr"
  grep -qF "$1" "$TEST_TMP/stderr"
}

# A sort that misbehaves, by the body on stdin, only for the list of test
# names; "$input" is a copy of what it was asked to sort.
stub_sort_of_names() {
  REAL_SORT="$(command -v sort)"
  export REAL_SORT
  { cat <<'STUB'
input="$(mktemp "$TEST_TMP/sort-XXXXXX")"
cat "$@" > "$input"
grep -q zz-marker "$input" || exec "$REAL_SORT" "$input"
STUB
    cat; } | stub_command sort
}

@test "analyzer: a list of test names that cannot be created stops it" {
  three_test_files
  # A directory in the place of the unsorted list.
  REAL_MKTEMP="$(command -v mktemp)"
  export REAL_MKTEMP
  stub_command mktemp <<'STUB'
d="$("$REAL_MKTEMP" "$@")" || exit 1
mkdir "$d/test-pairs-raw"
printf '%s\n' "$d"
STUB
  analyze
  analyzer_stopped_because "cannot write"
}

@test "analyzer: a write that fails half-way through the list of test names stops it" {
  # 10 files of about 2 KB against a file size limit of 8 KB: each file fits,
  # the list of all names does not. The shell ignores the signal, so the write
  # itself fails, as it does on a full disk.
  awk -v dir="$TEST_TMP/tests" 'BEGIN {
    for (f = 1; f <= 10; f++) {
      out = sprintf("%s/many-%02d.bats", dir, f)
      for (t = 1; t <= 20; t++)
        printf "@%s \"case %03d keeps every one of the listed records in the final result of the run\" { true; }\n", "test", t > out
      close(out)
    }
  }'
  ANALYZE_RC=0
  bash -c 'trap "" XFSZ; ulimit -f 8; exec "$@"' _ \
    "$COLLECT_DIR/ac-coverage-analyzer.sh" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "$TEST_TMP/tests" --stack bash-dev \
    > "$TEST_TMP/stdout" 2> "$TEST_TMP/stderr" || ANALYZE_RC=$?
  analyzer_stopped_because "cannot write"
}

@test "analyzer: a failing sort of the test names stops it" {
  three_test_files
  stub_sort_of_names <<'STUB'
"$REAL_SORT" "$input"
echo "sort: no space left" >&2
exit 2
STUB
  analyze
  analyzer_stopped_because "cannot sort"
}

@test "analyzer: a sort that loses a test name but reports success stops it" {
  three_test_files
  stub_sort_of_names <<'STUB'
"$REAL_SORT" "$input" | sed 1d
STUB
  analyze
  analyzer_stopped_because "3 lines written, 2 after the sort"
}

@test "analyzer: a line missing from the unsorted list stops it" {
  three_test_files
  stub_sort_of_names <<'STUB'
sed 1d "$input" > "$1"
"$REAL_SORT" "$1"
STUB
  analyze
  analyzer_stopped_because "3 lines written, 2 in the unsorted list"
}

@test "analyzer: test files that are not all read stop it" {
  three_test_files
  # Cut the list of test files short while the first of them is being read.
  REAL_GREP="$(command -v grep)"
  export REAL_GREP
  stub_command grep <<'STUB'
if [ "$1" = -oE ]; then
  for l in "$TMPDIR"/ac-cov-*/testfiles; do : > "$l"; done
fi
exec "$REAL_GREP" "$@"
STUB
  analyze
  analyzer_stopped_because "1 of 3 test files read"
}

@test "analyzer: a test file that cannot be read stops it, for every stack" {
  local stack path line n=0
  LOST_BECOMES=directory LOST=""
  while IFS='|' read -r stack path line; do
    echo "--- $stack $path"
    only_test_file "$path" "$line"
    # Readable, the file gives a complete answer with its one test.
    LOST=""
    stub_find_that_loses_a_file
    analyze "$stack"
    [ "$ANALYZE_RC" -eq 0 ]
    [ "$(jq '.unattributed_tests | length' "$TEST_TMP/stdout")" -eq 1 ]
    LOST="$TEST_TMP/tests/$path"
    analyze "$stack"
    analyzer_stopped_because "cannot read the test names of $path"
    n=$((n + 1))
  done < <(every_kind_of_test_file)
  [ "$n" -eq 11 ]
}

@test "analyzer: a readable test file without tests is valid, for every stack" {
  local stack path line text n=0
  while IFS='|' read -r stack path line; do
    for text in "" "no test is declared here"; do
      echo "--- $stack $path"
      only_test_file "$path" "$text"
      [ -n "$text" ] || : > "$TEST_TMP/tests/$path"
      analyze "$stack"
      cat "$TEST_TMP/stderr"
      [ "$ANALYZE_RC" -eq 0 ]
      jq -e '.name == "ac-coverage" and .unattributed_tests == []' "$TEST_TMP/stdout"
      n=$((n + 1))
    done
  done < <(every_kind_of_test_file)
  [ "$n" -eq 22 ]
}

# The byte itself cannot be in this file or in a shell variable, so the fixtures
# write it with printf.
@test "analyzer: a test file with a NUL byte stops it, for every stack" {
  local stack path line file place n=0
  while IFS='|' read -r stack path line; do
    # Between two tests, inside the declaration, and inside the name.
    for place in between declaration name; do
      echo "--- $stack $path: $place"
      only_test_file "$path" "$line"
      file="$TEST_TMP/tests/$path"
      case "$place" in
        between) printf '%s\n\0\n%s\n' "$line" "$line" > "$file" ;;
        declaration) printf '%s\0%s\n' "${line:0:4}" "${line:4}" > "$file" ;;
        name) printf '%s\0eeps%s\n' "${line%%eeps*}" "${line#*eeps}" > "$file" ;;
      esac
      analyze "$stack"
      analyzer_stopped_because "$path holds a NUL byte"
      n=$((n + 1))
    done
  done < <(every_kind_of_test_file)
  [ "$n" -eq 33 ]
}

# many_tests <count> — that many tests on stdout; the first one covers AC1.
many_tests() {
  awk -v n="$1" 'BEGIN {
    printf "@%s \"AC1 login shows the dashboard\" { true; }\n", "test"
    for (t = 2; t <= n; t++) printf "@%s \"another case %d\" { true; }\n", "test", t
  }'
}

# nul_after <tests> <lines> <tests> — one test file: tests, so many lines
# without a test, a NUL byte, more tests. Without the byte it passes the check.
nul_after() {
  local byte
  only_test_file "$KEY.bats" ""
  for byte in '' '\0'; do
    { many_tests "$1"
      awk -v n="$2" 'BEGIN { while (n-- > 0) print "# this line declares nothing at all" }'
      printf "$byte\n"
      many_tests "$3"; } > "$TEST_TMP/tests/$KEY.bats"
    [ -z "$byte" ] || break
    analyze
    [ "$ANALYZE_RC" -eq 0 ]
    jq -e '.status == "passed"' "$TEST_TMP/stdout"
  done
}

@test "analyzer and collector: a NUL byte that hides all or some tests of a file never gives a result" {
  local before lines after n=0
  # With GNU grep the byte hid 2 of 2, 2 of 3 and a large part of 5001 tests;
  # in the last two cases the check still passed.
  while read -r before lines after; do
    echo "--- $before tests, $lines lines, NUL byte, $after tests"
    nul_after "$before" "$lines" "$after"
    analyze
    analyzer_stopped_because "$KEY.bats holds a NUL byte"
    collect
    [ "$status" -eq 0 ]
    errored_because "$ANALYZER_STEP"
    errored_because "$KEY.bats holds a NUL byte"
    no_leftovers
    n=$((n + 1))
  done <<'CASES'
1 0 1
1 3000 2
5000 0 1
CASES
  [ "$n" -eq 3 ]
}

@test "analyzer: a NUL byte in one of several test files names that file" {
  three_test_files
  mkdir "$TEST_TMP/tests/deep folder"
  printf 'data \0' > "$TEST_TMP/tests/deep folder/raw 'data'.bats"
  analyze
  analyzer_stopped_because "deep folder/raw 'data'.bats holds a NUL byte"
  [ "$(grep -c 'NUL byte' "$TEST_TMP/stderr")" -eq 1 ]
}

@test "analyzer: a search for NUL bytes that fails stops it" {
  local tool
  three_test_files
  # Only the search deletes everything but NUL bytes, or runs find with cat.
  REAL_TR="$(command -v tr)" REAL_FIND="$(command -v find)"
  export REAL_TR REAL_FIND
  for tool in tr find; do
    echo "--- $tool"
    stub_command "$tool" <<'STUB'
case "${0##*/} $*" in
  "tr -dc "*) cat > /dev/null; exit 1 ;;
  "tr "*) exec "$REAL_TR" "$@" ;;
  "find "*" cat "*) exit 1 ;;
esac
exec "$REAL_FIND" "$@"
STUB
    analyze
    analyzer_stopped_because "cannot search the test files for NUL bytes"
    mv "$STUBS/$tool" "$TEST_TMP/used-$tool"
  done
}

@test "analyzer: a tool that fails while it takes the names from a test file stops it" {
  three_test_files
  # grep reports 1 for "no match" and 2 for an error.
  REAL_GREP="$(command -v grep)" REAL_SED="$(command -v sed)" REAL_AWK="$(command -v awk)"
  export REAL_GREP REAL_SED REAL_AWK
  stub_command grep <<'STUB'
[ "$1" != -oE ] || exit 2
exec "$REAL_GREP" "$@"
STUB
  analyze
  analyzer_stopped_because "cannot read the test names of $KEY.bats"
  mv "$STUBS/grep" "$TEST_TMP/used-grep"

  stub_command sed <<'STUB'
case "$1" in *'^@test'*) "$REAL_SED" "$@"; exit 1 ;; esac
exec "$REAL_SED" "$@"
STUB
  analyze
  analyzer_stopped_because "cannot read the test names of $KEY.bats"
  mv "$STUBS/sed" "$TEST_TMP/used-sed"

  only_test_file LostTest.kt "fun testKeepsTheRecord() {}"
  stub_command awk <<'STUB'
case "$1" in *Parameterized*) "$REAL_AWK" "$@"; exit 2 ;; esac
exec "$REAL_AWK" "$@"
STUB
  analyze mobile-dev
  analyzer_stopped_because "cannot read the test names of LostTest.kt"
}

@test "collector: an analyzer that cannot read a test file gives an errored check" {
  three_test_files
  LOST="$TEST_TMP/tests/other-2.bats" LOST_BECOMES=nothing
  stub_find_that_loses_a_file
  collect_with_stubs
  [ "$status" -eq 0 ]
  errored_because "$ANALYZER_STEP"
  errored_because "cannot read the test names of other-2.bats"
  no_leftovers
}

@test "collector: an analyzer that cannot sort the test names gives an errored check" {
  three_test_files
  stub_sort_of_names <<'STUB'
exit 2
STUB
  collect_with_stubs
  [ "$status" -eq 0 ]
  errored_because "$ANALYZER_STEP"
  no_leftovers
}

@test "analyzer: nothing in the test-name step writes into a pipe" {
  local script="$COLLECT_DIR/ac-coverage-analyzer.sh" step
  [ -f "$script" ]
  # The code between the two section headings, without comments and "||".
  step="$(awk '/^# Build pairs:/ { on = 1 } on && /^# -----/ { exit } on' "$script" \
    | sed -e 's/^[[:space:]]*#.*//' -e 's/||//g')"
  # The heading still marks the step: the loop and its write are in it.
  [[ "$step" == *"_extract_identifiers"* ]] || return 1
  [[ "$step" == *"printf '%s\\t%s\\n'"* ]] || return 1
  [[ "$step" == *'"$_TEST_PAIRS"'* ]] || return 1
  # A write to a full pipe can fail when interrupted under macOS bash 3.2.
  [[ "$step" != *"|"* ]] || return 1
  [[ "$step" != *">("* ]] || return 1
}

# --- failure paths ---

@test "collector: jq failing half-way through the envelope gives an errored check" {
  use_passing_analyzer
  stub_command jq <<'STUB'
case "$*" in
  *error_reason*) ;;
  *schema_version*) printf '{ "schema_version": '; echo "jq: no space left" >&2; exit 5 ;;
esac
exec "$REAL_JQ" "$@"
STUB
  collect_with_stubs
  [ "$status" -eq 0 ]
  errored_because "envelope"
  errored_because "no space left"
  no_leftovers
}

@test "collector: jq failing on every call still gives an errored check" {
  use_passing_analyzer
  stub_command jq <<'STUB'
exit 5
STUB
  collect_with_stubs
  [ "$status" -eq 0 ]
  errored_because "analyzer"
  no_leftovers
}

@test "collector: the errored check stays valid JSON without jq when values need escaping" {
  stub_command jq <<'STUB'
exit 5
STUB
  run env PATH="$STUBS:$PATH" "$COLLECTOR" --story-key "$KEY" \
    --story-file "$TEST_TMP/no \"such\" \\ story.md" --model 'odd"model\' \
    --output-dir "$OUT" --test-dir "$TEST_TMP/tests" --stack bash-dev
  [ "$status" -eq 0 ]
  errored_because "story file not readable"
}

@test "collector: failing to move the result into place gives an errored check" {
  use_passing_analyzer
  # Refuse only the move of a finished result; an errored one goes through.
  stub_command mv <<'STUB'
for a in "$@"; do
  if [ -f "$a" ] && ! grep -q errored "$a"; then echo "mv: refused" >&2; exit 1; fi
done
exec "$REAL_MV" "$@"
STUB
  collect_with_stubs
  [ "$status" -eq 0 ]
  errored_because "into place"
  no_leftovers
}

@test "collector: no temporary directory gives an errored check" {
  use_passing_analyzer
  stub_command mktemp <<'STUB'
exit 1
STUB
  collect_with_stubs
  [ "$status" -eq 0 ]
  errored_because "temporary directory"
  no_leftovers
}

@test "collector: a killed run does not leave the previous passing result behind" {
  use_passing_analyzer
  collect
  [ "$status" -eq 0 ]
  verdict_is APPROVE
  use_stub_analyzer <<'STUB'
kill -9 "$PPID"
sleep 1
STUB
  collect
  errored_because "did not finish"
}

@test "collector: analyzer output that is empty, not an object, or several documents gives an errored check" {
  local body
  for body in ':' 'printf "[]"' 'printf "{\"name\":"' \
    'printf "{\"name\":\"ac-coverage\",\"status\":\"passed\"}{\"name\":\"x\",\"status\":\"passed\"}"'; do
    use_stub_analyzer <<< "$body"
    collect
    [ "$status" -eq 0 ]
    errored_because "malformed JSON"
  done
  no_leftovers
}

# --- caller errors ---

@test "collector: a caller error exits 1 and leaves an existing result alone" {
  printf 'untouched\n' > "$RESULT"
  run "$COLLECTOR" --story-key "$KEY" --output-dir "$OUT"
  [ "$status" -eq 1 ]
  [ "$(cat "$RESULT")" = "untouched" ]
}

@test "collector: a result path that cannot be written exits 1 and says so" {
  mkdir "$RESULT"
  collect
  [ "$status" -eq 1 ]
  [[ "$output" == *"analysis-results.json"* ]]
}
