#!/usr/bin/env bats
# macos-bash32-job.bats — the macOS bash 3.2 tests of plugin-ci.yml cannot lose
# a test file unnoticed, every file runs in exactly one part, and the required
# check `macos-bash32` is green only when all parts passed.
#
# Three kinds of tests:
#   - on the real workflow and the real list
#   - on a small repository made by the test (FX), checked by the real
#     check-macos-bash32-tests.sh and with the real macos-bash32-part.sh in it
#   - on macos-bash32-part.sh alone, in FX, with stand-ins for bats, brew and
#     date on a PATH that has nothing else but links to a few plain tools
#
# Steps are found by what they do, never by a counted position.
# Nothing skips here: a missing workflow, list, script or tool is a failure.

load 'test_helper.bash'

setup() {
  common_setup
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd -P)"
  WORKFLOW="$REPO_ROOT/.github/workflows/plugin-ci.yml"
  LIST="$REPO_ROOT/.github/scripts/macos-bash32-tests.txt"
  CHECK="$REPO_ROOT/.github/scripts/check-macos-bash32-tests.sh"
  PART_SH="$REPO_ROOT/.github/scripts/macos-bash32-part.sh"
  MANIFEST="$BATS_TEST_DIRNAME/component-manifest.tsv"
  RUNNER="$REPO_ROOT/plugins/gaia/scripts/run-component-tests.sh"
  local needed
  for needed in "$WORKFLOW" "$LIST" "$CHECK" "$PART_SH" "$MANIFEST" "$RUNNER"; do
    [ -f "$needed" ] || { echo "missing: $needed"; return 1; }
  done
  command -v yq > /dev/null
  command -v jq > /dev/null
  TAB="$(printf '\t')"
  CR="$(printf '\r')"
  COPY="$TEST_TMP/workflow.yml"
  FX="$(cd "$TEST_TMP" && pwd -P)/repo"
  FX_WORKFLOW="$FX/.github/workflows/plugin-ci.yml"
  FX_LIST="$FX/.github/scripts/macos-bash32-tests.txt"
  # The file whose loss was once not noticed, and one that needs flock.
  VICTIM="plugins/gaia/tests/review-gate-proof-of-execution.bats"
  REGISTER="plugins/gaia/tests/findings-register.bats"
  RACE_FILE="plugins/gaia/tests/concurrent-sprint-lifecycle-scoped.bats"
  RACE_TEST="mixed parallel resolves and appends preserve all updates"
}
teardown() { common_teardown; }

# --- assertions on $output and $status ---

has() {
  [[ "$output" == *"$1"* ]] && return 0
  printf 'expected in the output: %s\n--- output:\n%s\n' "$1" "$output"
  return 1
}
has_not() {
  [[ "$output" != *"$1"* ]] && return 0
  printf 'not expected in the output: %s\n--- output:\n%s\n' "$1" "$output"
  return 1
}
exits() {
  [ "$status" -eq "$1" ] && return 0
  printf 'expected exit code %s, got %s%s\n--- output:\n%s\n' "$1" "$status" "${2:+ ($2)}" "$output"
  return 1
}
same() {
  [ "$1" = "$2" ] && return 0
  printf '%s\n--- expected:\n%s\n--- found:\n%s\n' "$3" "$1" "$2"
  return 1
}

# --- reading the real workflow ---

job() {
  [ -s "$TEST_TMP/workflow.json" ] || yq -o=json '.' "$WORKFLOW" > "$TEST_TMP/workflow.json"
  jq --arg j "$1" '.jobs[$j]' "$TEST_TMP/workflow.json"
}

# step_number <job> <regular expression> — the one step whose commands, without
# comment lines, match.
step_number() {
  local found
  found="$(job "$1" | jq --arg re "$2" '.steps | to_entries[] | select(.value.run != null)
    | select(.value.run | gsub("(^|\n)[ \t]*#[^\n]*"; "\n") | test($re)) | .key')"
  case "$found" in
    ''|*[!0-9]*) echo "not exactly one step of $1 matches: $2 (found: ${found:-none})" >&2; return 1 ;;
  esac
  printf '%s\n' "$found"
}
suites_step() { step_number macos-bash32-suites 'macos-bash32-part\.sh run'; }
race_step() { step_number macos-bash32-race '(^|[^A-Za-z0-9_./-])bats[ \t]'; }
race_runs() {
  local n
  n="$(race_step)" || return 1
  job macos-bash32-race | jq -r --argjson n "$n" '.steps[$n].env.RACE_RUNS'
}

# parts_of <job> — the numbers of its parts.
parts_of() {
  job "$1" | jq -e '.strategy.matrix.part[]' \
    || { echo "the job $1 has no parts" >&2; return 1; }
}

# The rows of the table in the suites job, without comments and empty lines.
table_rows() {
  local n
  n="$(suites_step)" || return 1
  job macos-bash32-suites | jq -r --argjson n "$n" '.steps[$n].run' \
    | awk '$1 ~ /^[0-9]+$/ && NF >= 3'
}

# simulate <job> [VAR=VALUE...] — run the test steps with the stand-in for bats
# of the check.
simulate() {
  local name="$1"; shift
  run env ${1+"$@"} bash "$CHECK" --simulate "$name"
}

# --- changing one row of a table ---

# change_row <workflow> <path> <filter or ""> <new text or ""> — change the one
# row with this path as its third word and this filter; no text removes it.
change_row() {
  ROW_PATH="$2" ROW_FILTER="$3" ROW_NEW="$4" awk '
    function filter_of(line) {
      sub(/^[ \t]*[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]*/, "", line)
      sub(/[ \t]+$/, "", line)
      return line
    }
    $1 ~ /^[0-9]+$/ && $3 == ENVIRON["ROW_PATH"] && filter_of($0) == ENVIRON["ROW_FILTER"] {
      changed++
      if (ENVIRON["ROW_NEW"] != "") {
        match($0, /^[ \t]*/)
        print substr($0, 1, RLENGTH) ENVIRON["ROW_NEW"]
      }
      next
    }
    { print }
    END { exit changed != 1 }' "$1" > "$1.changed" \
    || { echo "not exactly one table row for: $2 ${3:-}"; return 1; }
  mv "$1.changed" "$1"
}
drop_row() { change_row "$1" "$2" "${3:-}" ""; }

# --- the small repository ---

DEFAULT_TABLE='# seconds flock test [filter]

40 - t/a.bats
30 - t/b.bats
25 - component:pair
20 - t/c.bats
15 with t/lock.bats needs the tool
12 without t/lock.bats needs no tool'

# new_repository — the scripts, some test files and an empty workflow.
new_repository() {
  local letter
  rm -rf "${FX:?}"
  mkdir -p "$FX/.github/workflows" "$FX/.github/scripts" "$FX/t" \
    "$FX/plugins/gaia/tests" "$FX/plugins/gaia/scripts"
  cp "$PART_SH" "$FX/.github/scripts/macos-bash32-part.sh"
  cp "$RUNNER" "$FX/plugins/gaia/scripts/run-component-tests.sh"
  for letter in a b c d e f g h i j lock; do : > "$FX/t/$letter.bats"; done
  : > "$FX/t/notes.txt"
  : > "$FX/plugins/gaia/tests/one.bats"
  : > "$FX/plugins/gaia/tests/two.bats"
  printf 'pair\tone.bats\npair\ttwo.bats\n' > "$FX/plugins/gaia/tests/component-manifest.tsv"
  printf 'jobs:\n' > "$FX_WORKFLOW"
}

# add_job <name> <parts, as in "1, 2"> [runs-on] [another line of the job]
add_job() {
  {
    printf '  %s:\n    runs-on: %s\n' "$1" "${3:-macos-latest}"
    [ -z "${4:-}" ] || printf '    %s\n' "$4"
    printf '    strategy:\n      fail-fast: false\n      matrix:\n        part: [%s]\n    steps:\n' "$2"
  } >> "$FX_WORKFLOW"
}

# add_step <commands> [another line of the step]
add_step() {
  {
    printf '      - name: step\n'
    [ -z "${2:-}" ] || printf '        %s\n' "$2"
    printf '        env:\n          PART: ${{ matrix.part }}\n          PARTS: ${{ strategy.job-total }}\n'
    printf '        run: |\n'
    printf '%s\n' "$1" | awk '{ print "          " $0 }'
  } >> "$FX_WORKFLOW"
}

# finish_workflow <needed jobs, as in "x, y"> [command of the collecting job]
finish_workflow() {
  printf '  macos-bash32:\n    needs: [%s]\n    runs-on: ubuntu-latest\n    steps:\n      - run: %s\n' \
    "$1" "${2:-echo done}" >> "$FX_WORKFLOW"
}

# table_call <table> — the command that runs one part of a table.
table_call() {
  printf 'bash .github/scripts/macos-bash32-part.sh run "$PART" "$PARTS" <<%s\n%s\nTESTS\n' "'TESTS'" "$1"
}

record() { printf '%s\n' "$@" > "$FX_LIST"; }
record_default() {
  record t/a.bats t/b.bats t/c.bats plugins/gaia/tests/one.bats plugins/gaia/tests/two.bats \
    "t/lock.bats${TAB}needs the tool" "t/lock.bats${TAB}needs no tool" ${1+"$@"}
}

# fixture [parts] [table] [lines before the call] — one job that runs a table.
fixture() {
  local call
  new_repository
  call="$(table_call "${2:-$DEFAULT_TABLE}")"
  add_job macos-bash32-suites "${1:-1, 2}"
  add_step "${3:+$3
}$call"
  finish_workflow macos-bash32-suites
  record_default
}

# step_fixture <commands> <files on the list...> — one part, plain commands.
step_fixture() {
  local commands="$1"; shift
  new_repository
  add_job macos-bash32-suites 1
  add_step "$commands"
  finish_workflow macos-bash32-suites
  record "$@"
}

check() { run bash "$CHECK" --root "$FX" ${1+"$@"}; }
check_passes() {
  check
  exits 0 "the unchanged repository" || return 1
  has "OK: all "
}
# lost <entry> — the check named it as lost.
lost() { has "$1 is on the list but no macOS bash 3.2 job runs it"; }
not_lost() { has_not "$1 is on the list but no macOS bash 3.2 job runs it"; }

# --- running the script or a step alone ---

# stand_ins — fill BIN (bats, brew, date) and TOOLS (links to plain tools).
#
# bats writes one line per call to LOG:
#   CALL <files> <filter> <GAIA_CI_MACOS_BASH32> <flock found> <other tool found> <tags>
# From call STUB_FROM on it prints STUB_TAP and exits with STUB_RC. Each call
# moves the clock on by the seconds of the file in SECONDS_FILE, or by
# STUB_SECONDS. During the call for STUB_DURING it starts the time check.
stand_ins() {
  local tool path
  local links=()
  BIN="$TEST_TMP/bin"; TOOLS="$TEST_TMP/tools"; PREFIX="$TEST_TMP/prefix"
  LOG="$TEST_TMP/log"; CLOCK="$TEST_TMP/clock"; SECONDS_FILE="$TEST_TMP/seconds"
  TIMES="$TEST_TMP/times"; SUMMARY="$TEST_TMP/summary"; TABLE="$TEST_TMP/table"
  mkdir "$BIN" "$TOOLS" "$PREFIX" "$TEST_TMP/runner"
  : > "$LOG"
  : > "$SECONDS_FILE"
  echo 1000000 > "$CLOCK"
  for tool in awk basename bash cat chmod comm cp cut dirname env grep head ln ls mkdir mktemp mv \
    paste rm sed seq sleep sort tail tee touch tr uname uniq wc; do
    path="$(command -v "$tool")" || { echo "tool not found: $tool"; return 1; }
    links+=("$path")
  done
  ln -s "${links[@]}" "$TOOLS/"

  cat > "$BIN/bats" <<'STUB'
#!/bin/bash
filter=""; files=""; tags=""
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--filter) filter="$2"; shift 2 || exit 9 ;;
    --filter-tags) tags="$tags$2"; shift 2 || exit 9 ;;
    --tap) shift ;;
    -*) echo "stand-in for bats: unexpected option $1"; exit 9 ;;
    *) files="${files:+$files }$1"; shift ;;
  esac
done
flock=no; other=no
! command -v flock > /dev/null 2>&1 || flock=yes
! command -v lockf-other > /dev/null 2>&1 || other=yes
printf 'CALL\t%s\t%s\t%s\t%s\t%s\t%s\n' "$files" "$filter" "${GAIA_CI_MACOS_BASH32:-}" \
  "$flock" "$other" "$tags" >> "$LOG"
number="$(grep -c '^CALL' "$LOG")"
seconds="$(awk -v f="$files" '$1 == f { print $2 }' "$SECONDS_FILE")"
echo "$(($(cat "$CLOCK") + ${seconds:-${STUB_SECONDS:-0}}))" > "$CLOCK.next"
mv "$CLOCK.next" "$CLOCK"
if [ -n "${STUB_DURING:-}" ] && [ "$files" = "$STUB_DURING" ]; then
  bash .github/scripts/macos-bash32-part.sh time "part name" 70 > "$LOG.during" 2>&1 < /dev/null
  echo "exit code $?" >> "$LOG.during"
fi
if [ -n "${STUB_TAP:-}" ] && [ "$number" -ge "${STUB_FROM:-1}" ]; then
  printf '%s\n' "$STUB_TAP"
  exit "${STUB_RC:-0}"
fi
printf '1..1\nok 1 stand-in\n'
STUB

  cat > "$BIN/brew" <<'STUB'
#!/bin/bash
if [ "${1:-}" = "--prefix" ]; then echo "$PREFIX"; exit 0; fi
printf 'BREW\t%s\n' "$*" >> "$LOG"
if [ "$*" = "install util-linux" ] && [ -z "${STUB_NO_FLOCK:-}" ]; then
  mkdir -p "$PREFIX/bin"
  printf '#!/bin/bash\nexit 0\n' > "$PREFIX/bin/flock"
  cp "$PREFIX/bin/flock" "$PREFIX/bin/lockf-other"
  chmod +x "$PREFIX/bin/flock" "$PREFIX/bin/lockf-other"
fi
STUB

  cat > "$BIN/date" <<'STUB'
#!/bin/bash
[ "$*" = "+%s" ] || { echo "stand-in for date: unexpected arguments: $*" >&2; exit 9; }
cat "$CLOCK"
STUB
  chmod +x "$BIN/bats" "$BIN/brew" "$BIN/date"
}

# clean <VAR=VALUE...> <command...> — run in FX with nothing but the stand-ins,
# the plain tools and these variables.
clean() {
  ( cd "$FX" && exec env -i PATH="$BIN:$TOOLS" HOME="$TEST_TMP/runner" TMPDIR="$TEST_TMP/runner" \
      RUNNER_TEMP="$TEST_TMP/runner" LOG="$LOG" CLOCK="$CLOCK" PREFIX="$PREFIX" \
      SECONDS_FILE="$SECONDS_FILE" "$@" )
}

# clock <seconds> — set the clock to so many seconds after the start.
clock() { echo "$((1000000 + $1))" > "$CLOCK"; }

# table <line...> — write the table for run_part.
table() { printf '%s\n' "$@" > "$TABLE"; }

# run_part <part> <parts> [VAR=VALUE...] — run one part, with an empty log.
run_part() {
  local part="$1" parts="$2"; shift 2
  : > "$LOG"
  rm -rf "${PREFIX:?}/bin"
  run clean MACOS_PART_TIMES="$TIMES" MACOS_PART_START=1000000 ${1+"$@"} \
    bash .github/scripts/macos-bash32-part.sh run "$part" "$parts" < "$TABLE"
}

calls() { awk -F '\t' '$1 == "CALL" { print ($3 == "" ? $2 : $2 " | " $3) }' "$LOG"; }
number_of_calls() { calls | wc -l | tr -d ' '; }
no_calls() { same "" "$(cat "$LOG")" "nothing may be started"; }

# flock_order <log> — no flock before the one installation, then flock and
# nothing else of its folder.
flock_order() {
  awk -F '\t' '
    $1 == "BREW" { if (installed++ || $2 != "install util-linux") { print "unexpected brew call: " $2; bad = 1 } next }
    { flock = installed ? "yes" : "no" }
    $5 != flock  { print "flock found: " $5 " in: " $2 " " $3; bad = 1 }
    $6 != "no"   { print "another tool of the flock folder was found in: " $2; bad = 1 }
    END { exit bad }' "$1"
}

# play <job> <part> [VAR=VALUE...] — run the first step, the test step and the
# last step of a job of the real workflow with their own text and variables.
# The first one runs in an empty folder: there is no checkout yet. Their output
# goes to the files start, tests and time in TEST_TMP.
play() {
  local name="$1" part="$2" number last which n total line vars
  shift 2
  case "$name" in
    macos-bash32-suites) number="$(suites_step)" || return 1 ;;
    *)                   number="$(race_step)" || return 1 ;;
  esac
  total="$(job "$name" | jq '.strategy.matrix.part | length')"
  last="$(job "$name" | jq '.steps | length - 1')"
  : > "$LOG"
  : > "$TEST_TMP/github-env"
  : > "$SUMMARY"
  # Each part has a runner of its own.
  rm -rf "${PREFIX:?}/bin" "${TEST_TMP:?}/runner"
  mkdir -p "$TEST_TMP/empty" "$TEST_TMP/runner"
  for which in start tests time; do
    case "$which" in start) n=0 ;; tests) n="$number" ;; time) n="$last" ;; esac
    job "$name" | jq --argjson n "$n" --arg part "$part" --arg total "$total" '
      .steps[$n] | walk(if type == "string"
        then gsub("\\$\\{\\{ *matrix\\.part *\\}\\}"; $part) | gsub("\\$\\{\\{ *strategy\\.job-total *\\}\\}"; $total)
        else . end)' > "$TEST_TMP/step.json"
    jq -e '.run != null' "$TEST_TMP/step.json" > /dev/null \
      || { echo "the $which step of $name has no commands"; return 1; }
    if grep -qF '${{' "$TEST_TMP/step.json"; then
      echo "the $which step of $name uses an unknown value"; return 1
    fi
    jq -r '.run' "$TEST_TMP/step.json" > "$TEST_TMP/$which.sh"
    vars=(GITHUB_ENV="$TEST_TMP/github-env" GITHUB_STEP_SUMMARY="$SUMMARY" CI=true)
    while IFS= read -r line; do
      [ -z "$line" ] || vars+=("$line")
    done < "$TEST_TMP/github-env"
    while IFS= read -r line; do
      [ -z "$line" ] || vars+=("$line")
    done < <(jq -r '(.env // {}) | to_entries[] | "\(.key)=\(.value)"' "$TEST_TMP/step.json")
    clean "${vars[@]}" ${1+"$@"} bash -c '[ "$1" != start ] || cd "$2"; exec bash -e "$3"' \
      _ "$which" "$TEST_TMP/empty" "$TEST_TMP/$which.sh" > "$TEST_TMP/$which" 2>&1 < /dev/null \
      || { echo "the $which step of $name failed:"; cat "$TEST_TMP/$which"; return 1; }
  done
}

# real_files — FX with an empty file for every file of the real table, whose
# rows go to the file rows in TEST_TMP.
real_files() {
  new_repository
  cp "$MANIFEST" "$FX/plugins/gaia/tests/component-manifest.tsv"
  table_rows > "$TEST_TMP/rows" || return 1
  { awk '$3 !~ /^component:/ { print $3 }' "$TEST_TMP/rows"
    awk -F '\t' '{ print "plugins/gaia/tests/" $2 }' "$MANIFEST"
    echo "$RACE_FILE"
  } | sort -u > "$TEST_TMP/files"
  sed 's#/[^/]*$##' "$TEST_TMP/files" | sort -u > "$TEST_TMP/folders"
  ( cd "$FX" && xargs mkdir -p < "$TEST_TMP/folders" && xargs touch < "$TEST_TMP/files" )
}

# played_suites — play every part of the suites job of the real workflow, once
# for all tests of this file: VICTIM and REGISTER take 900 seconds, all other
# rows 600. PLAYED has the rows of the table and, for each part, the files
# <part>.log (with repository paths), <part>.time and <part>.summary.
played_suites() {
  local part parts new="$TEST_TMP/played"
  PLAYED="$BATS_FILE_TMPDIR/suites"
  [ ! -d "$PLAYED" ] || return 0
  mkdir "$new"
  stand_ins
  real_files
  cp "$TEST_TMP/rows" "$new/rows"
  parts="$(parts_of macos-bash32-suites)" || return 1
  printf '%s 900\n' "$VICTIM" "$REGISTER" > "$SECONDS_FILE"
  for part in $parts; do
    clock 0
    play macos-bash32-suites "$part" STUB_SECONDS=600 || return 1
    sed -e "s#$FX/##g" -e "s#[^/ $TAB]*/\.\./##g" "$LOG" > "$new/$part.log"
    cp "$TEST_TMP/time" "$new/$part.time"
    cp "$SUMMARY" "$new/$part.summary"
  done
  mv "$new" "$PLAYED"
}

# --- the recorded list and the real workflow ---

@test "list: the jobs run exactly the files on the recorded list" {
  grep -qxF "$REGISTER" "$LIST" || { echo "not on the list: $REGISTER"; return 1; }
  run bash "$CHECK"
  exits 0
  has "OK: all $(grep -c '^[^#]' "$LIST") entries"
}

@test "list: this file and the component partitions are recorded" {
  grep -qxF 'plugins/gaia/tests/macos-bash32-job.bats' "$LIST"
  local component path
  for component in scripts-lib scripts-sprint; do
    while IFS= read -r path; do
      grep -qxF "plugins/gaia/tests/$path" "$LIST" || { echo "not on the list: $path"; return 1; }
    done < <(awk -F '\t' -v c="$component" '$1 == c { print $2 }' "$MANIFEST")
  done
}

@test "list: a pull request that changes only the list starts this workflow" {
  [ "$(yq '.on.pull_request.paths[] | select(. == ".github/scripts/**")' "$WORKFLOW")" = ".github/scripts/**" ]
}

@test "table and list: a file taken off one of them alone is found and named" {
  local off_list off_table
  for off_list in "$REGISTER" "$VICTIM"; do
    off_table="$VICTIM"
    [ "$off_list" = "$REGISTER" ] || off_table="$REGISTER"
    grep -qxF "$off_list" "$LIST" || { echo "not on the list: $off_list"; return 1; }
    grep -vxF "$off_list" "$LIST" > "$TEST_TMP/list"
    cp "$WORKFLOW" "$COPY"
    drop_row "$COPY" "$off_table"
    run bash "$CHECK" --workflow "$COPY" --list "$TEST_TMP/list"
    exits 1
    has "$off_list runs in a macOS bash 3.2 job but is not on the list"
    lost "$off_table"
    not_lost "$off_list"
  done
}

@test "lost file: the race test and the flock test are recorded with their test names" {
  local n
  n="$(race_step)"
  yq "del(.jobs.\"macos-bash32-race\".steps[$n])" "$WORKFLOW" > "$COPY"
  drop_row "$COPY" plugins/gaia/tests/lock-helper.bats 'flock identity check yields VERIFIED'
  run bash "$CHECK" --workflow "$COPY"
  exits 1
  lost "$RACE_FILE (only the tests matching: $RACE_TEST)"
  lost "plugins/gaia/tests/lock-helper.bats (only the tests matching: flock identity check yields VERIFIED)"
}

@test "real table: the parts run every row once, take about the same time and keep the flock order" {
  local part parts files filter component flock seconds min max limit
  played_suites
  parts="$(parts_of macos-bash32-suites)"
  # What each row must start: seconds, files, filter.
  while read -r seconds flock files filter; do
    case "$files" in
      component:*)
        component="${files#component:}"
        files="$(awk -F '\t' -v c="$component" '$1 == c { printf "%s%s", sep, "plugins/gaia/tests/" $2; sep = " " }' "$MANIFEST")" ;;
    esac
    printf '%s\t%s\t%s\n' "$seconds" "$files" "$filter"
  done < "$PLAYED/rows" > "$TEST_TMP/expected"
  : > "$TEST_TMP/all-calls"
  : > "$TEST_TMP/sums"
  for part in $parts; do
    flock_order "$PLAYED/$part.log"
    awk -F '\t' '$1 == "CALL"' "$PLAYED/$part.log" > "$TEST_TMP/calls"
    [ -s "$TEST_TMP/calls" ] || { echo "part $part runs nothing"; return 1; }
    cat "$TEST_TMP/calls" >> "$TEST_TMP/all-calls"
    # The seconds of what this part ran.
    awk -F '\t' 'NR == FNR { s[$2 "\t" $3] = $1; next } { sum += s[$2 "\t" $3] } END { print sum + 0 }' \
      "$TEST_TMP/expected" "$TEST_TMP/calls" >> "$TEST_TMP/sums"
  done
  same "$(cut -f 2,3 "$TEST_TMP/expected" | sort)" "$(cut -f 2,3 "$TEST_TMP/all-calls" | sort)" \
    "each row runs in exactly one part"
  # The shortest part is at most 10 percent shorter than the longest.
  read -r min max <<< "$(sort -n "$TEST_TMP/sums" | awk 'NR == 1 { min = $1 } { max = $1 } END { print min, max }')"
  [ $(((max - min) * 10)) -le "$max" ] \
    || { echo "seconds of the parts:"; cat "$TEST_TMP/sums"; return 1; }
  # No part is so long that it warns from the first day.
  limit="$(job macos-bash32-suites | jq '."timeout-minutes"')"
  [ $((max * 100)) -le $((limit * 60 * 60)) ] \
    || { echo "more than 60 percent of the limit:"; cat "$TEST_TMP/sums"; return 1; }
  # The tests that need flock, or need it to be absent, say so.
  same "with" "$(awk -v f="$REGISTER" '$3 == f { print $2 }' "$PLAYED/rows")" "flock for $REGISTER"
  same "with" "$(awk '/flock identity check yields VERIFIED/ { print $2 }' "$PLAYED/rows")" "flock identity"
  same "without" "$(awk '/two-reaper serialisation/ { print $2 }' "$PLAYED/rows")" "lock tests without flock"
}

# --- lost files ---

@test "lost file: a row that is gone, a comment or narrowed is found, also a component" {
  fixture
  check_passes
  drop_row "$FX_WORKFLOW" t/a.bats
  change_row "$FX_WORKFLOW" t/b.bats "" "# 30 - t/b.bats"
  change_row "$FX_WORKFLOW" t/c.bats "" "20 - t/c.bats one test"
  drop_row "$FX_WORKFLOW" component:pair
  check
  exits 1
  lost t/a.bats
  lost t/b.bats
  lost t/c.bats
  has "t/c.bats (only the tests matching: one test) runs in a macOS bash 3.2 job but is not on the list"
  lost plugins/gaia/tests/one.bats
  lost plugins/gaia/tests/two.bats
  not_lost "t/lock.bats (only the tests matching: needs the tool)"
}

@test "lost file: a table that is never read does not count" {
  local call
  # Reached.
  fixture "1, 2" "" "false ||"
  check_passes
  # Not reached.
  fixture "1, 2" "" "true ||"
  check
  exits 1
  lost t/a.bats
  fixture "1, 2" "" "exit 0"
  check
  exits 1
  lost t/a.bats
  # The call itself is a comment, and so is the table.
  call="$(table_call "$DEFAULT_TABLE" | sed 's/^/# /')"
  step_fixture "$call" t/a.bats
  check
  exits 1
  lost t/a.bats
}

@test "lost file: a line that is gone, a comment, an echo, narrowed or never reached does not count" {
  local letter
  local files=(t/a.bats t/b.bats t/c.bats t/d.bats t/e.bats t/f.bats t/g.bats t/h.bats)
  step_fixture "$(printf 'bats %s\n' "${files[@]}")" "${files[@]}"
  check_passes
  # The line of g is gone, h still runs.
  step_fixture '# bats t/a.bats
echo "bats t/b.bats"
if false; then bats t/c.bats; fi
bats -f "one test" t/d.bats
bats --filter-tags "fast" t/e.bats
bats t/h.bats
exit 0
bats t/f.bats' "${files[@]}"
  check
  exits 1
  for letter in a b c d e f g; do lost "t/$letter.bats"; done
  not_lost t/h.bats
}

@test "lost file: a run in another job, in the collecting job, or in a step or job that can be skipped does not count" {
  local letter
  # Without the conditions every file counts.
  new_repository
  add_job macos-bash32-suites 1
  add_step 'bats t/lock.bats'
  add_step 'bats t/a.bats'
  add_step 'bats t/b.bats'
  add_step 'bats t/c.bats'
  add_job job-if 1;       add_step 'bats t/d.bats'
  add_job job-ignored 1;  add_step 'bats t/e.bats'
  add_job job-linux 1;    add_step 'bats t/f.bats'
  add_job job-unneeded 1; add_step 'bats t/g.bats'
  finish_workflow "macos-bash32-suites, job-if, job-ignored, job-linux, job-unneeded"
  record t/a.bats t/b.bats t/c.bats t/d.bats t/e.bats t/f.bats t/g.bats t/lock.bats
  check_passes

  new_repository
  add_job macos-bash32-suites 1
  add_step 'bats t/lock.bats'
  add_step 'bats t/a.bats' 'if: "false"'
  add_step 'bats t/b.bats' 'if: github.event_name == "push"'
  add_step 'bats t/c.bats' 'continue-on-error: true'
  add_job job-if 1 macos-latest 'if: "false"';                 add_step 'bats t/d.bats'
  add_job job-ignored 1 macos-latest 'continue-on-error: true'; add_step 'bats t/e.bats'
  add_job job-linux 1 ubuntu-latest;                           add_step 'bats t/f.bats'
  add_job job-unneeded 1;                                      add_step 'bats t/g.bats'
  add_job cross-platform-portability 1;                        add_step 'bats t/h.bats'
  add_job bats-shard 1 ubuntu-latest;                          add_step 'bats t/i.bats'
  finish_workflow "macos-bash32-suites, job-if, job-ignored, job-linux" "bats t/j.bats"
  record t/a.bats t/b.bats t/c.bats t/d.bats t/e.bats t/f.bats t/g.bats t/h.bats t/i.bats t/j.bats t/lock.bats
  check
  exits 1
  for letter in a b c d e f g h i j; do lost "t/$letter.bats"; done
  not_lost t/lock.bats
  has "job job-if has the condition: false"
  has "job job-ignored has continue-on-error"
  has "it only collects results"
}

@test "lost file: an ignored failure in a step is found, wherever the call is" {
  local form at name number line commands needs=""
  local files=()
  new_repository
  # One job for each form and place, with three files of its own.
  for form in or background pipe errexit clean; do
    for at in 1 2 3; do
      [ "$form-$at" != clean-2 ] || break
      name="$form-$at"
      commands=""
      for number in 1 2 3; do
        line="bats t/$name-$number.bats"
        if [ "$number" -eq "$at" ]; then
          case "$form" in
            or)         line="$line || true" ;;
            background) line="$line > /dev/null 2>&1 &" ;;
            pipe)       line="$line | cat" ;;
            errexit)    line="set +e
$line" ;;
          esac
        fi
        commands="$commands$line
"
        : > "$FX/t/$name-$number.bats"
        files+=("t/$name-$number.bats")
      done
      add_job "$name" 1
      add_step "$commands"
      needs="$needs${needs:+, }$name"
    done
  done
  # The step fails in the end, but goes on after the failure.
  add_job late 1
  add_step 'bats t/a.bats || failed=1
bats t/b.bats
exit "${failed:-0}"'
  # A call in the background whose exit code is taken later is right.
  add_job waited 1
  add_step 'bats t/c.bats &
pid=$!
bats t/d.bats
wait "$pid"'
  finish_workflow "$needs, late, waited"
  record "${files[@]}" t/a.bats t/b.bats t/c.bats t/d.bats
  check
  exits 1
  has "a failure of t/or-2-2.bats is ignored in job or-2"
  # After `set +e` every failure is ignored except the one of the last command.
  same "a
background-1-1
background-2-2
background-3-3
errexit-1-1
errexit-1-2
errexit-2-2
or-1-1
or-2-2
or-3-3
pipe-1-1
pipe-2-2
pipe-3-3" "$(sed -n 's#.*a failure of t/\(.*\)\.bats is ignored in job .*#\1#p' <<< "$output" | sort)" \
    "exactly these failures are ignored"
}

@test "lost file: a call that starts late in the background is waited for" {
  # Its failure cannot change the result, because the step ends before it.
  step_fixture 'bats t/a.bats
{ sleep 0.4; bats t/b.bats; } > /dev/null 2>&1 &' t/a.bats t/b.bats
  check
  exits 1
  has "a failure of t/b.bats is ignored in job macos-bash32-suites"
  has_not "a failure of t/a.bats"
  not_lost t/b.bats
  # Right: the first call stops the step, the other one had begun before it.
  step_fixture '{ sleep 0.2; bats t/a.bats; } &
pid=$!
bats t/b.bats
wait "$pid"' t/a.bats t/b.bats
  check_passes
}

@test "lost file: a call that is repeated must stop the step the last time too" {
  step_fixture 'bats t/a.bats
bats t/b.bats
bats t/a.bats || true' t/a.bats t/b.bats
  check
  exits 1
  has "a failure of t/a.bats is ignored in job macos-bash32-suites"
  has_not "a failure of t/b.bats"
}

@test "lost file: a step that fails when it runs again cannot be checked" {
  step_fixture '[ ! -e "$HOME/again" ] || exit 1
: > "$HOME/again"
bats t/a.bats' t/a.bats
  check
  exits 2
  has "job macos-bash32-suites, part 1: a test step does not run twice"
}

@test "lost file: an ignored failure in macos-bash32-part.sh is found" {
  local on_failure
  fixture 1
  check_passes
  # A script that runs the same rows, first one that stops at a failure.
  for on_failure in 'exit 1' 'true'; do
    cat > "$FX/.github/scripts/macos-bash32-part.sh" <<SCRIPT
while read -r seconds flock test filter; do
  case "\$seconds" in [0-9]*) ;; *) continue ;; esac
  case "\$test" in
    component:*) set -- bash plugins/gaia/scripts/run-component-tests.sh "\${test#component:}" ;;
    *) set -- bats \${filter:+-f "\$filter"} "\$test" ;;
  esac
  "\$@" < /dev/null || $on_failure
done
SCRIPT
    [ "$on_failure" = true ] || check_passes
  done
  check
  exits 1
  has "a failure of t/a.bats is ignored in job macos-bash32-suites"
  has "a failure of t/b.bats is ignored in job macos-bash32-suites"
}

# --- every file in exactly one part ---

@test "parts of a job: a file in more than one part is named, only the race job may repeat" {
  new_repository
  add_job macos-bash32-suites "1, 2"
  add_step "$(table_call "$DEFAULT_TABLE")"
  add_job macos-bash32-race "1, 2"
  add_step 'bats t/d.bats
bats t/d.bats'
  finish_workflow "macos-bash32-suites, macos-bash32-race"
  record_default t/d.bats
  check_passes
  new_repository
  add_job macos-bash32-suites "1, 2, 3"
  add_step 'bats t/a.bats
[ "$PART" = 2 ] || bats -f "one test" t/b.bats
[ "$PART" != 2 ] || bats t/c.bats'
  add_job macos-bash32-race "1, 2"
  add_step 'bats t/d.bats'
  finish_workflow "macos-bash32-suites, macos-bash32-race"
  record t/a.bats "t/b.bats${TAB}one test" t/c.bats t/d.bats
  check
  exits 1
  has "t/a.bats runs in more than one part of macos-bash32-suites: 1, 2, 3"
  has "t/b.bats (only the tests matching: one test) runs in more than one part of macos-bash32-suites: 1, 3"
  has_not "t/c.bats"
  has_not "t/d.bats"
}

@test "parts of a job: a part without tests and a step that runs none are errors" {
  step_fixture '[ "$PART" != 2 ] || exit 0
bats t/a.bats' t/a.bats
  check_passes
  yq '.jobs."macos-bash32-suites".strategy.matrix.part = [1, 2]' "$FX_WORKFLOW" > "$COPY"
  check --workflow "$COPY"
  exits 1
  has "job macos-bash32-suites: no test file runs in part 2"
  has_not "no test file runs in part 1"
  not_lost t/a.bats
  step_fixture 'echo done' t/a.bats
  check
  exits 1
  has "job macos-bash32-suites: no test file runs in part 1"
  lost t/a.bats
}

@test "parts of a job: a step may run its tests in one part only" {
  new_repository
  add_job macos-bash32-suites "1, 2"
  add_step '[ "$PART" = 1 ] || exit 0
bats t/a.bats'
  add_step '[ "$PART" = 2 ] || exit 0
bats t/b.bats'
  finish_workflow macos-bash32-suites
  record t/a.bats t/b.bats
  check_passes
}

@test "parts of a job: a matrix that cannot be read is refused with the name of the job" {
  local change
  fixture
  check_passes
  for change in \
    '.include = [{"part": 3}]' \
    '.exclude = [{"part": 1}]' \
    '.part = [1, 1]' \
    ' = {"shard": [1, 2]}' \
    '.part = "${{ fromJSON(needs.x.outputs.parts) }}"' \
    ' = "${{ fromJSON(needs.x.outputs.matrix) }}"'; do
    yq ".jobs.\"macos-bash32-suites\".strategy.matrix$change" "$FX_WORKFLOW" > "$COPY"
    [ "$(yq -o=json "$COPY" | cksum)" != "$(yq -o=json "$FX_WORKFLOW" | cksum)" ]
    check --workflow "$COPY"
    exits 2 "$change"
    has "job macos-bash32-suites: the matrix must be one list named part"
  done
}

# --- the simulation of the check ---

@test "simulation: a condition on the CI environment is decided as on macOS in CI" {
  new_repository
  add_job macos-bash32-suites 1
  add_step '[ "${CI:-}" = true ] || exit 0
bats t/a.bats'
  add_step '[ "${GITHUB_ACTIONS:-}" = true ] || exit 0
bats t/b.bats'
  add_step '[ "${RUNNER_OS:-}" = macOS ] || exit 0
bats t/c.bats'
  add_step '[ "${GITHUB_EVENT_NAME:-}" = pull_request ] || exit 0
bats t/d.bats'
  add_step '[ "$(uname -s)" = Darwin ] || exit 0
bats t/e.bats'
  add_step '[ "$(uname)" = Darwin ] || exit 0
bats t/f.bats'
  finish_workflow macos-bash32-suites
  record t/a.bats t/b.bats t/c.bats t/d.bats t/e.bats t/f.bats
  check_passes
  step_fixture 'bats t/b.bats
[ "${CI:-}" != true ] || exit 0
bats t/a.bats' t/a.bats t/b.bats
  check
  exits 1
  lost t/a.bats
  not_lost t/b.bats
}

@test "simulation: a step that names bats only in a comment is not started" {
  new_repository
  add_job macos-bash32-suites 1
  add_step '# Some bats tests need a tool that is only there on macOS.
only-on-macos --install'
  add_step 'bats t/a.bats'
  finish_workflow macos-bash32-suites
  record t/a.bats
  check_passes
}

@test "simulation: counting the tests of a file is no run of it" {
  step_fixture 'bats --count t/b.bats
bats t/b.bats
bats --count t/a.bats' t/a.bats t/b.bats
  check
  exits 1
  lost t/a.bats
  not_lost t/b.bats
}

@test "simulation: an option of bats without a value stops the check" {
  local option pid waited
  for option in -f --filter --filter-tags --jobs; do
    step_fixture "bats t/a.bats $option" t/a.bats
    # In its own process group, so that nothing is left when it does not end.
    set -m
    bash "$CHECK" --root "$FX" > "$TEST_TMP/out" 2>&1 < /dev/null 3>&- &
    pid=$!
    set +m
    waited=0
    while kill -0 "$pid" 2> /dev/null; do
      if [ "$waited" -ge 100 ]; then
        kill -9 -- "-$pid"
        wait "$pid" 2> /dev/null || true
        echo "the check does not end for: bats t/a.bats $option"
        return 1
      fi
      sleep 0.1
      waited=$((waited + 1))
    done
    status=0
    wait "$pid" || status=$?
    output="$(cat "$TEST_TMP/out")"
    exits 2 "$option"
    has "bats option $option has no value"
  done
}

@test "simulation: --print shows each entry once, --simulate can run one part" {
  local one two
  fixture "1, 2, 3"
  check --print
  exits 0
  same "$(sort "$FX_LIST")" "$output" "what the jobs run"
  fixture
  check --simulate macos-bash32-suites
  exits 0
  same 7 "$(grep -c '^CALL' <<< "$output")" "calls of all parts"
  check --simulate macos-bash32-suites 1
  exits 0
  one="$(grep '^CALL' <<< "$output" | cut -f 2,3)"
  check --simulate macos-bash32-suites 2
  exits 0
  two="$(grep '^CALL' <<< "$output" | cut -f 2,3)"
  [ -n "$one" ]
  [ -n "$two" ]
  same "$(sort "$FX_LIST")" "$(printf '%s\n%s\n' "$one" "$two" | sed "s/$TAB\$//" | sort)" "both parts together"
  check --simulate macos-bash32-suites 3
  exits 2
  has "job macos-bash32-suites has no part 3"
}

# --- missing things ---

@test "list: a file deleted from the repository is found and named" {
  new_repository
  # Written by hand: a job without a matrix counts as one part.
  cat > "$FX_WORKFLOW" <<'YML'
jobs:
  parts:
    runs-on: macos-latest
    steps:
      - run: |
          bats t/a.bats
          bats t/b.bats
  macos-bash32:
    needs: [parts]
    runs-on: ubuntu-latest
    steps:
      - run: echo done
YML
  record t/a.bats t/b.bats
  check_passes
  mv "$FX/t/b.bats" "$FX/t/gone"
  check
  exits 1
  has "t/b.bats is on the list but not in the repository"
  # Also when its line goes too and only the list still names it.
  grep -v 'b.bats' "$FX_WORKFLOW" > "$COPY"
  check --workflow "$COPY"
  exits 1
  has "t/b.bats is on the list but not in the repository"
}

@test "list: a missing workflow, list or entry set is a failure, not a pass" {
  step_fixture 'bats t/a.bats' t/a.bats
  check_passes
  check --workflow "$TEST_TMP/none.yml"
  exits 2
  has "workflow not found"
  check --list "$TEST_TMP/none.txt"
  exits 2
  has "list not found"
  printf '# only a comment\n\n' > "$TEST_TMP/empty.txt"
  check --list "$TEST_TMP/empty.txt"
  exits 2
  has "the list is empty"
}

@test "list: a missing macos-bash32-part.sh is a failure, not a pass" {
  fixture
  check_passes
  rm "$FX/.github/scripts/macos-bash32-part.sh"
  check
  case "$status" in 1|2) ;; *) exits 1 ;; esac
  has "macos-bash32-part.sh"
}

# --- the required check ---

# collect <classify> <change type> <suites> <race> — run the collecting job's
# own step from the workflow, with these values in place of the expressions.
collect() {
  local line value n
  local vars=()
  if [ ! -s "$TEST_TMP/collect.sh" ]; then
    n="$(step_number macos-bash32 'macos-bash32-result\.sh')" || return 1
    job macos-bash32 | jq -r --argjson n "$n" '.steps[$n].env | to_entries[] | "\(.key)=\(.value)"' > "$TEST_TMP/collect.env"
    job macos-bash32 | jq -r --argjson n "$n" '.steps[$n].run' > "$TEST_TMP/collect.sh"
  fi
  while IFS= read -r line; do
    case "${line#*=}" in
      '${{ needs.diff-classify.result }}')              value="$1" ;;
      '${{ needs.diff-classify.outputs.change_type }}') value="$2" ;;
      '${{ needs.macos-bash32-suites.result }}')        value="$3" ;;
      '${{ needs.macos-bash32-race.result }}')          value="$4" ;;
      *) echo "unexpected value: $line"; return 1 ;;
    esac
    vars+=("${line%%=*}=$value")
  done < "$TEST_TMP/collect.env"
  [ "${#vars[@]}" -eq 4 ] || { echo "expected four values, got ${#vars[@]}"; return 1; }
  run env "${vars[@]}" bash -c 'cd "$1" && bash -e "$2"' _ "$REPO_ROOT" "$TEST_TMP/collect.sh"
}

@test "required check: successful when all parts succeeded" {
  collect success code success success
  exits 0
}

@test "required check: successful when the change is docs-only" {
  collect success docs-only skipped skipped
  exits 0
}

@test "required check: every other result of a part fails" {
  local change bad
  for change in code docs-only ""; do
    for bad in failure cancelled skipped "" unknown; do
      collect success "$change" "$bad" success
      [ "$status" -eq 1 ] || { echo "suites '$bad' passed for '$change'"; return 1; }
      collect success "$change" success "$bad"
      [ "$status" -eq 1 ] || { echo "race '$bad' passed for '$change'"; return 1; }
      [ "$bad" = "skipped" ] && [ "$change" = "docs-only" ] && continue
      collect success "$change" "$bad" "$bad"
      [ "$status" -eq 1 ] || { echo "both '$bad' passed for '$change'"; return 1; }
    done
    collect success "$change" skipped cancelled
    [ "$status" -eq 1 ]
    collect success "$change" failure skipped
    [ "$status" -eq 1 ]
  done
}

@test "required check: a change classification that did not succeed fails" {
  local bad
  for bad in failure cancelled skipped ""; do
    collect "$bad" "" skipped skipped
    [ "$status" -eq 1 ] || { echo "classification '$bad' passed"; return 1; }
    collect "$bad" docs-only skipped skipped
    [ "$status" -eq 1 ] || { echo "classification '$bad' passed with docs-only"; return 1; }
  done
}

@test "required check: the decision script refuses missing arguments" {
  run bash "$REPO_ROOT/.github/scripts/macos-bash32-result.sh"
  [ "$status" -eq 1 ]
  run bash "$REPO_ROOT/.github/scripts/macos-bash32-result.sh" success docs-only
  [ "$status" -eq 1 ]
  run bash "$REPO_ROOT/.github/scripts/macos-bash32-result.sh" success docs-only race
  [ "$status" -eq 1 ]
}

@test "required check: keeps its name, always runs and waits for every part" {
  # A required job that is skipped counts as passed, so nothing may skip it.
  job macos-bash32 | jq -e '
    .name == "macos-bash32" and .if == "always()" and ."runs-on" == "ubuntu-latest"
    and (.needs | sort) == ["diff-classify", "macos-bash32-race", "macos-bash32-suites"]
    and (has("continue-on-error") | not)
    and all(.steps[]; (has("if") or has("continue-on-error")) | not)'
  [ "$(yq '[.jobs[] | select(.name == "macos-bash32")] | length' "$WORKFLOW")" -eq 1 ]
}

# --- the parts ---

@test "parts: no higher time limit, no ignored failure, the same condition" {
  local part
  for part in macos-bash32-suites macos-bash32-race; do
    job "$part" | jq -e --arg if "needs.diff-classify.outputs.change_type != 'docs-only'" '
      ."timeout-minutes" == 70 and ."runs-on" == "macos-latest" and .if == $if
      and (.needs | if type == "array" then . else [.] end) == ["diff-classify"]
      and all(., .steps[]; has("continue-on-error") | not)'
  done
}

@test "parts: one failed part stops no other, in the race job and in the suites job" {
  local part
  for part in macos-bash32-race macos-bash32-suites; do
    job "$part" | jq -e '.strategy."fail-fast" == false and (.strategy.matrix.part | length) >= 2' \
      || { echo "$part: needs at least two parts and fail-fast: false"; return 1; }
    # The number is also in the messages, "part 3" of two parts would mislead.
    same "$(job "$part" | jq '.strategy.matrix.part | length' | xargs seq 1)" "$(parts_of "$part")" "the numbers of the parts"
    same "$part (\${{ matrix.part }})" "$(job "$part" | jq -r .name)" "the name shows the part"
  done
}

@test "parts: all prepare the runner with the same steps" {
  # Everything before the step that runs tests.
  local suites race n need
  n="$(race_step)"
  race="$(job macos-bash32-race | jq -S --argjson n "$n" '.steps[:$n]')"
  for need in 'actions/checkout' '/bin/bash --version' 'BSD tools are in use' 'brew install bats-core jq' 'brew install yq' 'export PATH=\"/usr/bin:/bin:/usr/sbin:/sbin:' 'PyYAML jsonschema'; do
    grep -qF "$need" <<< "$race" || { echo "missing: $need"; return 1; }
  done
  n="$(suites_step)"
  suites="$(job macos-bash32-suites | jq -S --argjson n "$n" '.steps[:$n]')"
  diff <(echo "$suites") <(echo "$race")
}

@test "race: the parts together run the test 50 times" {
  local parts runs part
  parts="$(job macos-bash32-race | jq '.strategy.matrix.part | unique | length')"
  runs="$(race_runs)"
  [ "$((parts * runs))" -eq 50 ]
  # The name still selects exactly one test.
  [ "$(bats --count -f "$RACE_TEST" "$REPO_ROOT/$RACE_FILE")" -eq 1 ]
  for part in $(parts_of macos-bash32-race); do
    run bash "$CHECK" --simulate macos-bash32-race "$part"
    exits 0
    # Each call: the race test alone, with the flag that makes it check the shell.
    [ "$(grep -cxF "CALL$TAB$RACE_FILE$TAB$RACE_TEST${TAB}1" <<< "$output")" -eq "$runs" ]
    [ "$(grep -c '^CALL' <<< "$output")" -eq "$runs" ]
  done
}

@test "race: a failure, a skip or an empty plan stops the part, in the last run too" {
  local from runs
  runs="$(race_runs)"
  for from in 1 "$runs"; do
    simulate macos-bash32-race STUB_FROM="$from" STUB_RC=1 STUB_TAP='1..1
not ok 1 race'
    exits 1
    has "failed on run $from/$runs"
    simulate macos-bash32-race STUB_FROM="$from" STUB_TAP='1..1
ok 1 race # skip no tool'
    exits 1
    [[ "$output" == *"must not skip"*"run $from/$runs"* ]] || false
    simulate macos-bash32-race STUB_FROM="$from" STUB_TAP='1..0'
    exits 1
    has "zero tests executed on run $from/$runs"
  done
  # A crash without a "not ok" line, and a "not ok" with a good exit code.
  simulate macos-bash32-race STUB_RC=1 STUB_TAP='1..1'
  exits 1
  simulate macos-bash32-race STUB_TAP='1..1
not ok 1 race'
  exits 1
}

@test "race: refuses to start when flock is there or the number of runs is wrong" {
  local bad n
  simulate macos-bash32-race STUB_FLOCK=1
  exits 1
  has "flock is unexpectedly available"
  has_not "CALL"
  n="$(race_step)"
  job macos-bash32-race | jq -r --argjson n "$n" '.steps[$n].run' > "$TEST_TMP/race.sh"
  # With stand-ins, so that a missing check cannot start the real test.
  new_repository
  stand_ins
  for bad in "" 0 many; do
    run clean RACE_RUNS="$bad" RACE_PART=1 bash -e "$TEST_TMP/race.sh" < /dev/null
    [ "$status" -ne 0 ]
    has "RACE_RUNS"
    no_calls
  done
}

@test "suites: every part stops when flock is there too early, the race job never installs it" {
  local part parts
  [ "$(job macos-bash32-race | grep -c 'util-linux')" -eq 0 ]
  parts="$(parts_of macos-bash32-suites)"
  for part in $parts; do
    run env STUB_FLOCK=1 bash "$CHECK" --simulate macos-bash32-suites "$part"
    exits 1
    has "flock is unexpectedly available"
    has_not "CALL$TAB"
  done
}

# --- macos-bash32-part.sh: the table ---

@test "table: a bad row is refused with its line and reason, in every part, before any test starts" {
  local seconds="seconds must be a whole number from 1 to 9999"
  local words="expected: seconds flock test [filter]"
  local flock="flock must be -, without or with"
  local i part
  local cases=(
    "0 - t/d.bats"                     "$seconds"
    "007 - t/d.bats"                   "$seconds"
    "1.5 - t/d.bats"                   "$seconds"
    "10000 - t/d.bats"                 "$seconds"
    "99999999999999999999 - t/d.bats"  "$seconds"
    "-5 - t/d.bats"                    "$seconds"
    "+5 - t/d.bats"                    "$seconds"
    "many - t/d.bats"                  "$seconds"
    "- t/d.bats one test"              "$seconds"
    "  - t/d.bats"                     "$words"
    "10 t/d.bats"                      "$words"
    "10"                               "$words"
    "10 maybe t/d.bats"                "$flock"
    "10 t/d.bats one test"             "$flock"
    "10 - t/none.bats"                 "no such test file: t/none.bats"
    "10 - t"                           "no such test file: t"
    "10 - t/notes.txt"                 "no such test file: t/notes.txt"
    "10 - component:none"              "no such component: none"
    "10 - component:pair one test"     "a component takes no filter"
    "10 - t/d.bats$CR"                 "carriage return"
    "10 - t/d.bats one test$CR"        "carriage return"
    "10 - t/a.bats"                    "same entry as line 2"
    "9${TAB}with$TAB  t/a.bats "       "same entry as line 2"
  )
  new_repository
  stand_ins
  # The same table with a good row in this place is fine.
  table '# a comment' '60 - t/a.bats' '10 - t/d.bats' '50 - t/b.bats' '40 - t/c.bats'
  run_part 1 2
  exits 0
  [ -s "$LOG" ] || { echo "a good table runs nothing"; return 1; }
  i=0
  while [ "$i" -lt "${#cases[@]}" ]; do
    table '# a comment' '60 - t/a.bats' "${cases[$i]}" '50 - t/b.bats' '40 - t/c.bats'
    # The row can belong to only one of the parts; both refuse it.
    for part in 1 2; do
      run_part "$part" 2
      exits 1 "part $part, row: ${cases[$i]}"
      has "macos-bash32-part.sh: table line 3: ${cases[$((i + 1))]}"
      no_calls
    done
    i=$((i + 2))
  done
}

@test "table: an empty table, a wrong part and an empty part are refused before any test starts" {
  local bad
  new_repository
  stand_ins
  table '# only a comment' ''
  run_part 1 1
  exits 1
  has "macos-bash32-part.sh: the table is empty"
  : > "$TABLE"
  run_part 1 1
  exits 1
  has "macos-bash32-part.sh: the table is empty"
  table '30 - t/a.bats' '20 - t/b.bats'
  for bad in 0 3 "" -1 x 1.5 01; do
    run_part "$bad" 2
    exits 1 "part '$bad' of 2"
    has "macos-bash32-part.sh: part must be a number from 1 to 2"
    no_calls
  done
  for bad in 0 "" x; do
    run_part 1 "$bad"
    exits 1 "part 1 of '$bad'"
    has "macos-bash32-part.sh: the number of parts must be a whole number, at least 1"
    no_calls
  done
  # Two rows cannot fill three parts; the other parts stop too.
  for bad in 1 2 3; do
    run_part "$bad" 3
    exits 1 "part $bad of 3"
    has "macos-bash32-part.sh: part 3 of 3 is empty"
    no_calls
  done
}

@test "table: a file that also runs in a component is refused, in every part" {
  local own="plugins/gaia/tests/one.bats" part row
  new_repository
  stand_ins
  # The rows can land in one part or in two.
  for row in "30 - $own" "30 - $own one test"; do
    table '40 - component:pair' '35 - t/a.bats' "$row"
    for part in 1 2; do
      run_part "$part" 2
      exits 1 "part $part, row: $row"
      has "macos-bash32-part.sh: table line 3: $own also runs in component:pair"
      no_calls
    done
    run_part 1 1
    exits 1
    no_calls
  done
  printf 'other\ttwo.bats\n' >> "$FX/plugins/gaia/tests/component-manifest.tsv"
  table '40 - component:pair' '35 - component:other'
  run_part 1 1
  exits 1
  has "macos-bash32-part.sh: table line 2: plugins/gaia/tests/two.bats also runs in component:pair"
  no_calls
  # The check says so too.
  fixture 1 "$DEFAULT_TABLE
9 - $own"
  check
  exits 1
  has "$own also runs in component:pair"
}

@test "table: a last line without a newline is read" {
  new_repository
  stand_ins
  printf '30 - t/a.bats\n20 - t/b.bats' > "$TABLE"
  run_part 1 1
  exits 0
  same "t/a.bats
t/b.bats" "$(calls | sort)" "both rows run"
}

@test "table: longest first, each row to the part with the smallest sum, whatever the order of the rows" {
  local order part all
  new_repository
  stand_ins
  # 100 and 100 open the parts, 60 makes 160 in part 1, 40 and 40 make 180 in
  # part 2, 9 goes to part 1. Equal seconds: by path, then by filter.
  for order in one reversed; do
    if [ "$order" = one ]; then
      table '40 - t/f.bats' '9 - t/d.bats' '100 - t/a.bats two' '60 - t/c.bats' '40 - t/e.bats' '100 - t/a.bats one'
    else
      table '100 - t/a.bats one' '40 - t/e.bats' '60 - t/c.bats' '100 - t/a.bats two' '9 - t/d.bats' '40 - t/f.bats'
    fi
    run_part 1 2
    exits 0
    same "t/a.bats | one
t/c.bats
t/d.bats" "$(calls | sort)" "part 1, order: $order"
    run_part 2 2
    exits 0
    same "t/a.bats | two
t/e.bats
t/f.bats" "$(calls | sort)" "part 2, order: $order"
    # Three parts: 100, 100 and 60, then 40 and 40 to part 3, 9 to part 1.
    all=""
    for part in 1 2 3; do
      run_part "$part" 3
      exits 0
      all="$all$part: $(calls | sort | paste -s -d, -)
"
    done
    same "1: t/a.bats | one,t/f.bats
2: t/a.bats | two,t/d.bats
3: t/c.bats,t/e.bats
" "$all" "three parts, order: $order"
  done
  # Equal seconds and no filter: the order of the paths decides.
  for order in one reversed; do
    if [ "$order" = one ]; then
      table '50 - t/a.bats' '50 - t/b.bats' '50 - t/c.bats'
    else
      table '50 - t/c.bats' '50 - t/b.bats' '50 - t/a.bats'
    fi
    run_part 1 2
    exits 0
    same "t/a.bats
t/c.bats" "$(calls | sort)" "equal seconds, order: $order"
  done
}

# --- macos-bash32-part.sh: the run ---

@test "run: rows without flock first, then its installation, then the rows with flock and no other tool of it" {
  local part
  new_repository
  stand_ins
  table '40 with t/a.bats' '30 without t/b.bats' '20 - t/c.bats' '10 with t/lock.bats needs the tool'
  run_part 1 1
  exits 0
  flock_order "$LOG"
  same "t/b.bats t/c.bats" "$(sed -n 1,2p "$LOG" | cut -f 2 | sort | paste -s -d ' ' -)" "before the installation"
  same "BREW${TAB}install util-linux" "$(sed -n 3p "$LOG")" "the installation"
  same "t/a.bats t/lock.bats" "$(sed -n '4,$p' "$LOG" | cut -f 2 | sort | paste -s -d ' ' -)" "after the installation"
  # Only a part that needs flock installs it.
  table '40 without t/a.bats' '30 - t/b.bats'
  run_part 1 1
  exits 0
  same "t/a.bats t/b.bats" "$(cut -f 2 "$LOG" | sort | paste -s -d ' ' -)" "no installation without a need"
  # An installation that brings no flock.
  table '40 with t/a.bats'
  run_part 1 1 STUB_NO_FLOCK=1
  exits 1
  has "flock is missing after its installation"
  same 0 "$(number_of_calls)" "no test runs"
  # Too early: every part stops, also one with nothing but rows that need it.
  table '40 with t/a.bats' '30 without t/b.bats' '20 - t/c.bats'
  printf '#!/bin/bash\nexit 0\n' > "$BIN/flock"
  chmod +x "$BIN/flock"
  for part in 1 2 3; do
    run_part "$part" 3
    exits 1 "part $part"
    has "flock is unexpectedly available"
    no_calls
  done
}

@test "run: a failure, no test or a missing result stops the part and names the file" {
  local i flock rc text reason first
  local cases=(
    1 '1..1
ok 1 fine'             "failed (exit code 1)"
    1 '1..1
not ok 1 broken'       "failed (exit code 1)"
    0 '1..2
ok 1 fine
not ok 2 broken'       "a test failed"
    0 '1..0'           "no test ran"
    0 'ok 1 fine'      "no test ran"
    0 '1..3
ok 1 fine
ok 2 fine'             "2 of 3 tests ran"
  )
  new_repository
  stand_ins
  for flock in - without with; do
    table "30 $flock t/a.bats" "20 $flock t/b.bats needs this" "10 $flock component:pair"
    i=0
    while [ "$i" -lt "${#cases[@]}" ]; do
      rc="${cases[$i]}"; text="${cases[$((i + 1))]}"; reason="${cases[$((i + 2))]}"
      i=$((i + 3))
      run_part 1 1 STUB_FROM=1 STUB_RC="$rc" STUB_TAP="$text"
      exits 1 "$flock, $reason"
      same 1 "$(number_of_calls)" "no later file runs"
      first="$(calls)"
      case "$first" in
        t/a.bats)                ;;
        "t/b.bats | needs this") first="t/b.bats (needs this)" ;;
        *)                       first="pair component tests" ;;
      esac
      has "macos-bash32-part.sh: $first: $reason"
      # The log shows what bats said.
      has "$text"
    done
  done
  # The last file counts as much as the first.
  run_part 1 1 STUB_FROM=3 STUB_RC=1 STUB_TAP='1..1
ok 1 fine'
  exits 1
  same 3 "$(number_of_calls)" "the first two pass"
}

@test "run: a skipped test is allowed only in rows that do not name flock" {
  local flock
  new_repository
  stand_ins
  for flock in - without with; do
    table "30 $flock t/a.bats" "20 $flock t/b.bats"
    run_part 1 1 STUB_FROM=1 STUB_TAP='1..2
ok 1 fine
ok 2 other # skip no tool'
    if [ "$flock" = - ]; then
      exits 0
      same 2 "$(number_of_calls)" "both files run"
    else
      exits 1 "$flock"
      has "macos-bash32-part.sh: $(calls): a test was skipped"
      same 1 "$(number_of_calls)" "no later file runs"
    fi
  done
}

@test "run: one log section for each row, the flag for the lock tests, no hardware tests" {
  new_repository
  stand_ins
  table "$DEFAULT_TABLE"
  run_part 1 1
  exits 0
  same "::group::pair component tests
::group::t/a.bats
::group::t/b.bats
::group::t/c.bats
::group::t/lock.bats (needs no tool)
::group::t/lock.bats (needs the tool)" "$(grep '^::group::' <<< "$output" | sort)" "the sections"
  # Each section is closed and has one plan line.
  same 6 "$(grep -cx '::endgroup::' <<< "$output")" "closed sections"
  same 6 "$(grep -c '^1\.\.1$' <<< "$output")" "plan lines"
  same 6 "$(awk -F '\t' '$1 == "CALL" && $4 == "1" && $7 == "!hardware-dependent"' "$LOG" | wc -l | tr -d ' ')" \
    "calls with the flag, each with the tag filter once"
}

# --- the time of a part ---

# time_check [VAR=VALUE...] -- <arguments> — start the time check.
time_check() {
  local vars=(MACOS_PART_START=1000000 MACOS_PART_TIMES="$TIMES" GITHUB_STEP_SUMMARY="$SUMMARY")
  while [ "$1" != -- ]; do vars+=("$1"); shift; done
  shift
  : > "$SUMMARY"
  run clean "${vars[@]}" bash .github/scripts/macos-bash32-part.sh time ${1+"$@"} < /dev/null
}

# timed_run — a real run of four files: 800, 200, 600 and 750 seconds.
timed_run() {
  new_repository
  stand_ins
  printf '%s\n' 't/a.bats 800' 't/b.bats 200' 't/c.bats 600' 't/d.bats 750' > "$SECONDS_FILE"
  table '9 - t/b.bats' '8 with t/c.bats' '7 - t/a.bats' '6 without t/d.bats one test'
  run_part 1 1
  exits 0
}

@test "time: a warning above 60 percent, with the name, the minutes, the limit and the three longest files" {
  local text="part name used 42 of 70 minutes (61 percent). Longest test files: t/a.bats 800 s, t/d.bats (one test) 750 s, t/c.bats 600 s"
  timed_run
  clock 2562
  time_check -- "part name" 70
  exits 0
  same "::warning::$text" "$(grep '^::warning::' <<< "$output")" "the warning"
  has_not "t/b.bats"
  same "$text" "$(cat "$SUMMARY")" "the summary of the run"
  # 70 minutes are 4200 seconds, 60 percent are 2520.
  clock 2521
  time_check -- "part name" 70
  exits 0
  has "::warning::part name used 42 of 70 minutes (60 percent). Longest test files: t/a.bats 800 s"
  clock 2520
  time_check -- "part name" 70
  exits 0
  has_not "::warning::"
  same "" "$(cat "$SUMMARY")" "no summary without a warning"
  # The limit is the one that is handed over.
  time_check -- "part name" 60
  exits 0
  has "::warning::part name used 42 of 60 minutes (70 percent)."
}

@test "time: a file that is still running counts until now" {
  new_repository
  stand_ins
  printf '%s\n' 't/a.bats 100' 't/b.bats 2600' > "$SECONDS_FILE"
  table '9 without t/a.bats' '8 with t/b.bats'
  run_part 1 1 STUB_DURING=t/b.bats
  exits 0
  [ -f "$LOG.during" ] || { echo "no time check during the run"; return 1; }
  output="$(cat "$LOG.during")"
  has "::warning::part name used 45 of 70 minutes (64 percent). Longest test files: t/b.bats 2600 s, t/a.bats 100 s"
  has "exit code 0"
}

@test "time: the check never fails, a missing or broken value gives a notice" {
  local bad
  timed_run
  clock 2562
  # The last one is later than now.
  for bad in "" soon 10e5 -5 1009999; do
    time_check MACOS_PART_START="$bad" -- "part name" 70
    exits 0 "start '$bad'"
    has "::notice::part name: no time check: the start time is missing or wrong"
    has_not "::warning::"
  done
  for bad in "" 0 many -70 1.5; do
    time_check -- "part name" "$bad"
    exits 0 "limit '$bad'"
    has "::notice::part name: no time check: the limit is missing or wrong"
    has_not "::warning::"
  done
  time_check --
  exits 0 "no arguments"
  has "::notice::"
  # Without the times of the files the part is still too slow.
  printf 'what\nis this\t\t\n' > "$TEST_TMP/broken"
  for bad in "" "$TEST_TMP/none" "$TEST_TMP/broken" "$TEST_TMP"; do
    time_check MACOS_PART_TIMES="$bad" -- "part name" 70
    exits 0 "times '$bad'"
    has "::notice::part name: the times of the test files are missing or wrong"
    has "::warning::part name used 42 of 70 minutes (61 percent)."
  done
  for bad in "$TEST_TMP" "$TEST_TMP/none/summary"; do
    time_check GITHUB_STEP_SUMMARY="$bad" -- "part name" 70
    exits 0 "summary '$bad'"
    has "::notice::part name: the summary cannot be written"
    has "::warning::part name used 42 of 70 minutes (61 percent)."
  done
}

@test "time: a run ends with its measured seconds as rows for the table" {
  local row
  timed_run
  for row in '800 - t/a.bats' '200 - t/b.bats' '600 with t/c.bats' '750 without t/d.bats one test'; do
    grep -qxF "$row" <<< "$output" || { echo "no such line: $row"; echo "$output"; return 1; }
  done
  # A file that takes no time still gets a valid row.
  : > "$SECONDS_FILE"
  table '40 - t/a.bats' '30 - component:pair'
  run_part 1 1
  exits 0
  for row in '1 - t/a.bats' '1 - component:pair'; do
    grep -qxF "$row" <<< "$output" || { echo "no such line: $row"; echo "$output"; return 1; }
  done
}

# time_steps <job> — the first step stores the start, the last one always
# checks the time.
time_steps() {
  local name="$1" steps last
  job "$name" | jq -e '(.steps[0].run // "") | contains("GITHUB_ENV")' > /dev/null \
    || { echo "the first step of $name does not store the start time"; return 1; }
  steps="$(job "$name" | jq '.steps | length')"
  last="$(step_number "$name" 'macos-bash32-part\.sh time')" || return 1
  same "$((steps - 1))" "$last" "the last step of $name checks the time" || return 1
  same 'always()' "$(job "$name" | jq -r '.steps[-1].if')" "the last step of $name always runs"
}

@test "time: the suites job warns with its own name, limit and longest files" {
  local part parts limit file seen=0
  time_steps macos-bash32-suites
  played_suites
  parts="$(parts_of macos-bash32-suites)"
  limit="$(job macos-bash32-suites | jq '."timeout-minutes"')"
  for part in $parts; do
    output="$(cat "$PLAYED/$part.time")"
    has "::warning::macos-bash32-suites ($part) used "
    has " of $limit minutes ("
    same "$(sed -n 's/^::warning:://p' "$PLAYED/$part.time")" "$(cat "$PLAYED/$part.summary")" "the summary of the run"
    for file in "$VICTIM" "$REGISTER"; do
      if grep -qF "$TAB$file$TAB" "$PLAYED/$part.log"; then has "$file 900 s"; seen=$((seen + 1)); fi
    done
  done
  same 2 "$seen" "both long files run"
}

@test "time: the race job warns with its own name, limit and its one file" {
  local part limit runs seconds warning
  time_steps macos-bash32-race
  new_repository
  mkdir -p "$FX/${RACE_FILE%/*}"
  : > "$FX/$RACE_FILE"
  stand_ins
  limit="$(job macos-bash32-race | jq '."timeout-minutes"')"
  runs="$(race_runs)"
  # For each run so long that all runs together need two thirds of the limit.
  seconds=$((limit * 40 / runs + 1))
  for part in $(parts_of macos-bash32-race); do
    clock 0
    play macos-bash32-race "$part" STUB_SECONDS="$seconds"
    output="$(cat "$TEST_TMP/time")"
    has "::warning::macos-bash32-race ($part) used $((runs * seconds / 60)) of $limit minutes ("
    warning="$(sed -n 's/^::warning:://p' "$TEST_TMP/time")"
    case "$warning" in
      *"Longest test files: $RACE_FILE"*" $((runs * seconds)) s") ;;
      *) echo "the file or its seconds are missing: $warning"; return 1 ;;
    esac
    same 1 "$(grep -o '[.]bats' <<< "$warning" | wc -l | tr -d ' ')" "one file"
    same "$warning" "$(cat "$SUMMARY")" "the summary of the run"
    # The file ends before the time check, else it would count until then.
    same "start end" "$(cut -f 1 "$TEST_TMP/runner/macos-part-times.tsv" | paste -s -d ' ' -)" "the notes of the step"
  done
}
