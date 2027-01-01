#!/usr/bin/env bash
# macos-bash32-part.sh — run one part of the macOS bash 3.2 tests, and warn
# when a part needs too much of its time limit.
#
# Usage:
#   macos-bash32-part.sh run <part> <parts> < table
#   macos-bash32-part.sh time <name of the part> <limit in minutes>
#   macos-bash32-part.sh note start|end <test file>
#
# run: every line of the table is `<seconds> <flock> <test> [filter]`. Empty
# lines and lines that start with # are left out.
#   seconds  how long the test takes on macOS; decides which part gets it
#   flock    `without`: a test of the lock without flock, it must not skip
#            `with`:    needs flock, runs after its installation, must not skip
#            `-`:       everything else, runs without flock
#   test     path of a .bats file, or component:<name> for a component of
#            component-manifest.tsv
#   filter   the rest of the line: only the tests whose names match; not for a
#            component
# Every part reads the whole table and refuses it when one line is wrong, so
# that no line can be passed over. The first failure ends the run.
#
# time: always exits 0. It reads what `run` and `note` wrote; `note` is for a
# step that starts its test file by itself.
#
# Environment: MACOS_PART_START (seconds since 1970 when the job began) and
# MACOS_PART_TIMES (file for the times of the test files).
#
# Runs on bash 3.2 and with BSD tools, from the root of the repository.

set -euo pipefail
LC_ALL=C
export LC_ALL

TAB="$(printf '\t')"
CR="$(printf '\r')"
NL='
'
MANIFEST="plugins/gaia/tests/component-manifest.tsv"
SCRATCH=""
trap '[ -z "$SCRATCH" ] || rm -rf "$SCRATCH"' EXIT

die() { printf '::error::macos-bash32-part.sh: %s\n' "$1" >&2; exit 1; }

# note <start|end> <time> <label>
note() {
  [ -z "${MACOS_PART_TIMES:-}" ] || printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$MACOS_PART_TIMES"
}

# --- run ---

# read_table — read the table from standard input into ROWS: seconds, flock,
# test, filter and line number, separated by tabs.
read_table() {
  local line seconds flock test filter key first known="$NL" number=0
  ROWS=""
  # The second condition keeps a last line that has no newline.
  while IFS= read -r line || [ -n "$line" ]; do
    number=$((number + 1))
    case "$line" in *"$CR"*) die "table line $number: carriage return" ;; esac
    read -r seconds flock test filter <<< "$line" || true
    case "$seconds" in ''|'#'*) continue ;; esac
    [ -n "$test" ] || die "table line $number: expected: seconds flock test [filter]"
    # No leading zero: bash would read 010 as 8.
    case "$seconds" in
      0*|*[!0-9]*|?????*) die "table line $number: seconds must be a whole number from 1 to 9999" ;;
    esac
    case "$flock" in
      -|without|with) ;;
      *) die "table line $number: flock must be -, without or with" ;;
    esac
    case "$test" in
      component:*)
        awk -F '\t' -v c="${test#component:}" '$1 == c { found = 1 } END { exit !found }' "$MANIFEST" \
          || die "table line $number: no such component: ${test#component:}"
        # It would run the whole component all the same.
        [ -z "$filter" ] || die "table line $number: a component takes no filter" ;;
      *.bats) [ -f "$test" ] || die "table line $number: no such test file: $test" ;;
      *) die "table line $number: no such test file: $test" ;;
    esac
    key="$NL$test$TAB$filter$TAB"
    case "$known" in
      *"$key"*)
        first="${known#*"$key"}"
        die "table line $number: same entry as line ${first%%"$NL"*}" ;;
    esac
    known="$known$test$TAB$filter$TAB$number$NL"
    ROWS="$ROWS$seconds$TAB$flock$TAB$test$TAB$filter$TAB$number$NL"
  done
  [ -n "$ROWS" ] || die "the table is empty"
}

# refuse_doubles — no file may run by itself and again inside a component, or
# in two components.
refuse_doubles() {
  local double
  double="$(printf '%s' "$ROWS" | awk -F '\t' '
    NR == FNR { if ($3 ~ /^component:/) line[substr($3, 11)] = $5; else own[$3] = $5; next }
    !($1 in line) { next }
    {
      file = "plugins/gaia/tests/" $2
      if (file in own)     { print "table line " own[file] ": " file " also runs in component:" $1; exit }
      if (file in seen)    { print "table line " line[$1] ": " file " also runs in component:" seen[file]; exit }
      seen[file] = $1
    }' - "$MANIFEST")"
  [ -z "$double" ] || die "$double"
}

# choose_rows <part> <parts> — the rows of this part, into MINE. Longest first,
# each to the part with the smallest sum; equal seconds are ordered by name, so
# the order of the lines does not matter.
choose_rows() {
  MINE="$(printf '%s' "$ROWS" | sort -t "$TAB" -k1,1nr -k3,3 -k4,4 | awk -F '\t' -v OFS='\t' -v part="$1" -v parts="$2" '
    {
      to = 1
      for (i = 2; i <= parts; i++) if (sum[i] + 0 < sum[to] + 0) to = i
      sum[to] += $1
      if (to == part) print $2, $3, $4
    }
    END { for (i = 1; i <= parts; i++) if (!(i in sum) || !sum[i]) { print "empty", i; exit } }')"
  case "$NL$MINE" in
    *"${NL}empty$TAB"*) die "part ${MINE##*"empty$TAB"} of $2 is empty" ;;
  esac
}

# run_row <flock> <test> <filter>
run_row() {
  local flock="$1" test="$2" filter="$3" label rc=0 begin end problem
  case "$test" in
    component:*)
      label="${test#component:} component tests"
      set -- bash plugins/gaia/scripts/run-component-tests.sh "${test#component:}" ;;
    *)
      # Without a filter the label must be exactly the path: the evidence of a
      # test file is read from the log section with that name.
      label="$test${filter:+ ($filter)}"
      set -- bats --tap --filter-tags '!hardware-dependent' ${filter:+-f "$filter"} "$test" ;;
  esac
  echo "::group::$label"
  begin="$(date +%s)"
  note start "$begin" "$label"
  "$@" 2>&1 < /dev/null | tee "$SCRATCH/out" || rc=$?
  end="$(date +%s)"
  note end "$end" "$label"
  echo "::endgroup::"
  [ "$rc" -eq 0 ] || die "$label: failed (exit code $rc)"
  # An exit code of 0 alone does not show that a test ran.
  problem="$(awk -v flock="$flock" '
    /^not ok/                      { failed = 1 }
    /^1\.\.[0-9]+$/ && plan == ""  { plan = substr($0, 4) + 0 }
    /^ok [0-9]/                    { passed++; if (tolower($0) ~ /# skip/) skipped = 1 }
    END {
      if (failed)                         print "a test failed"
      else if (!plan)                     print "no test ran"
      else if (passed + 0 != plan)        print passed + 0 " of " plan " tests ran"
      else if (skipped && flock != "-")   print "a test was skipped"
    }' "$SCRATCH/out")"
  [ -z "$problem" ] || die "$label: $problem"
  end=$((end - begin))
  [ "$end" -gt 0 ] || end=1
  MEASURED="$MEASURED$end $flock $test${filter:+ $filter}$NL"
}

# run_rows <with|other> — the rows of this part that need flock, or the others.
run_rows() {
  local flock test filter
  while IFS="$TAB" read -r flock test filter; do
    case "$1:$flock" in
      with:with|other:-|other:without) run_row "$flock" "$test" "$filter" ;;
    esac
  done <<< "$MINE"
}

run_part() {
  local part="${1:-}" parts="${2:-}"
  case "$parts" in
    ''|0*|*[!0-9]*|????*) die "the number of parts must be a whole number, at least 1" ;;
  esac
  case "$part" in
    ''|0*|*[!0-9]*|????*) die "part must be a number from 1 to $parts" ;;
  esac
  [ "$part" -le "$parts" ] || die "part must be a number from 1 to $parts"
  read_table
  refuse_doubles
  choose_rows "$part" "$parts"
  # With flock on the PATH the tests of the lock without flock prove nothing.
  if command -v flock > /dev/null 2>&1; then
    die "flock is unexpectedly available before its installation"
  fi

  # Some tests check the shell and the BSD tools when this is set.
  export GAIA_CI_MACOS_BASH32=1
  SCRATCH="$(mktemp -d)"
  [ -z "${MACOS_PART_TIMES:-}" ] || : > "$MACOS_PART_TIMES"
  MEASURED=""
  run_rows other
  case "$NL$MINE" in
    *"${NL}with$TAB"*)
      brew install util-linux
      # Only flock: the other tools of util-linux would hide the BSD ones.
      mkdir "$SCRATCH/flock"
      ln -s "$(brew --prefix util-linux)/bin/flock" "$SCRATCH/flock/flock"
      export PATH="$SCRATCH/flock:$PATH"
      command -v flock > /dev/null 2>&1 || die "flock is missing after its installation"
      run_rows with ;;
  esac
  echo "All test files of part $part of $parts passed. Measured, as lines for the table:"
  printf '%s' "$MEASURED"
}

# --- time ---

# longest_files <now> — the three longest, a file without an end until now.
longest_files() {
  awk -F '\t' -v now="$1" '
    NF != 3 || $2 !~ /^[0-9]+$/    { next }
    $1 == "start"                  { begin[$3] = $2 }
    $1 == "end" && ($3 in begin)   { sum[$3] += $2 - begin[$3]; delete begin[$3] }
    END {
      for (file in begin) sum[file] += now - begin[file]
      for (file in sum) print sum[file] "\t" file
    }' "$MACOS_PART_TIMES" | sort -t "$TAB" -k1,1nr -k2,2 \
    | awk -F '\t' 'NR <= 3 { printf "%s%s %s s", sep, $2, $1; sep = ", " }'
}

check_time() {
  local name="${1:-macOS part}" limit="${2:-}" start="${MACOS_PART_START:-}" now used text longest=""
  now="$(date +%s)"
  case "$start" in ''|0*|*[!0-9]*|????????????*) start=$((now + 1)) ;; esac
  if [ "$start" -gt "$now" ]; then
    echo "::notice::$name: no time check: the start time is missing or wrong"
    return
  fi
  case "$limit" in
    ''|0*|*[!0-9]*|?????*)
      echo "::notice::$name: no time check: the limit is missing or wrong"
      return ;;
  esac
  used=$((now - start))
  text="$name used $((used / 60)) of $limit minutes ($((used * 100 / (limit * 60))) percent)."
  if [ $((used * 100)) -le $((limit * 60 * 60)) ]; then
    echo "$text"
    return
  fi
  if [ -f "${MACOS_PART_TIMES:-}" ]; then longest="$(longest_files "$now")"; fi
  if [ -z "$longest" ]; then
    echo "::notice::$name: the times of the test files are missing or wrong"
    longest="not known"
  fi
  text="$text Longest test files: $longest"
  echo "::warning::$text"
  # The braces also catch the message of the shell when it cannot open the file.
  { printf '%s\n' "$text" >> "${GITHUB_STEP_SUMMARY:-}"; } 2> /dev/null \
    || echo "::notice::$name: the summary cannot be written"
}

command="${1:-}"
[ $# -eq 0 ] || shift
case "$command" in
  run) run_part "$@" ;;
  time)
    # A warning must never change the result of the job.
    check_time "$@" || true
    exit 0 ;;
  note)
    case "${1:-}" in start|end) ;; *) die "note needs start or end" ;; esac
    [ -n "${2:-}" ] || die "note needs a test file"
    note "$1" "$(date +%s)" "$2" ;;
  *) die "unknown command: $command" ;;
esac
