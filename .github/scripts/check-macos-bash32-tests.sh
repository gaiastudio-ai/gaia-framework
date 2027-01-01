#!/usr/bin/env bash
# check-macos-bash32-tests.sh — check that the macOS bash 3.2 jobs of
# plugin-ci.yml really run every test file on the recorded list.
#
# The list (.github/scripts/macos-bash32-tests.txt) names the test files that
# must run on macOS with the system bash 3.2. Without this check a file could
# drop out of the jobs and every test would still pass.
#
# How it decides that a file runs: the shell steps of the jobs are executed
# with a stand-in for bats that only writes down what it was asked to run. A
# name in a comment, in an echo, behind `exit 0` or in a branch that is never
# taken is therefore not counted. Nothing is installed and no test runs. The
# steps see the environment of a pull request on macOS, and a job with a matrix
# runs once for each of its parts.
#
# A step counts only when a failure in it blocks a merge:
#   - its job runs on macOS and the collecting job `macos-bash32` needs it
#   - the job has no condition except the docs-only one
#   - neither the job nor the step has `continue-on-error`
#   - the step has no `if:`
#
# The comparison goes both ways: a listed file that does not run and a file
# that runs without being listed are both errors, because an unlisted file
# could be lost later without anybody noticing. A file may run in only one part
# of a job; only the race job repeats its test on purpose.
#
# When all this is right, every call of bats is made to fail once; of identical
# calls, as in the race job, only the first and the last. The step must then fail
# too and start nothing more, else a failure of that file is ignored.
#
# Usage:
#   check-macos-bash32-tests.sh [--root DIR] [--workflow FILE] [--list FILE]
#   check-macos-bash32-tests.sh --print        print what the jobs run, in the
#                                              format of the list
#   check-macos-bash32-tests.sh --simulate JOB [PART]
#                                              run the test steps of one job, or
#                                              of one part, with the stand-in,
#                                              show their output, then one line
#                                              per call:
#                                              CALL<TAB>file<TAB>filter<TAB>flag
#     The stand-in reads: STUB_TAP (text it prints), STUB_RC (its exit code),
#     STUB_FROM (first call these apply to), STUB_FLOCK=1 (offer a flock).
#
# Exit codes: 0 the list and the jobs agree; 1 they differ, or a step fails;
#             2 the check cannot be made (missing file or tool, bad arguments).
#
# Needs mikefarah yq and jq. Runs on bash 3.2 and with BSD tools.

set -euo pipefail
LC_ALL=C
export LC_ALL

ME="check-macos-bash32-tests.sh"
COLLECTOR="macos-bash32"
RACE="macos-bash32-race"
DOCS_ONLY_CONDITION="needs.diff-classify.outputs.change_type != 'docs-only'"
TAB="$(printf '\t')"

cannot() { printf '%s: cannot check: %s\n' "$ME" "$1" >&2; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
WORKFLOW=""
LIST=""
MODE="check"
SIM_JOB=""
SIM_PART=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root|--workflow|--list|--simulate)
      [ $# -ge 2 ] && [ -n "$2" ] || cannot "$1 needs a value"
      case "$1" in
        --root)     ROOT="$2" ;;
        --workflow) WORKFLOW="$2" ;;
        --list)     LIST="$2" ;;
        --simulate)
          MODE="simulate"; SIM_JOB="$2"
          case "${3:-}" in ''|--*) ;; *) SIM_PART="$3"; shift ;; esac ;;
      esac
      shift 2 ;;
    --print) MODE="print"; shift ;;
    *) cannot "unknown argument: $1" ;;
  esac
done
[ -d "$ROOT" ] || cannot "no such folder: $ROOT"
ROOT="$(cd "$ROOT" && pwd -P)"
WORKFLOW="${WORKFLOW:-$ROOT/.github/workflows/plugin-ci.yml}"
LIST="${LIST:-$ROOT/.github/scripts/macos-bash32-tests.txt}"
[ -f "$WORKFLOW" ] || cannot "workflow not found: $WORKFLOW"
command -v yq >/dev/null 2>&1 || cannot "yq is not installed"
command -v jq >/dev/null 2>&1 || cannot "jq is not installed"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/macos-bash32-check.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/tools" "$WORK/stubs" "$WORK/prefix" "$WORK/prefix/bin" "$WORK/tmp"
yq -o=json '.' "$WORKFLOW" > "$WORK/workflow.json" 2>"$WORK/err" \
  || cannot "workflow is not valid YAML: $(head -1 "$WORK/err")"

# --- the stand-ins ---

# The system tools without flock: the jobs refuse to start their fallback
# tests when flock is there, and most Linux hosts have it.
ln -s /usr/bin/* "$WORK/tools/" 2>/dev/null || true
ln -s /bin/* "$WORK/tools/" 2>/dev/null || true
rm -f "$WORK/tools/flock"

# One line for each file in STUB_CALLS, one for each call in STUB_CALLS.first.
# Only builtins where possible: the check starts it hundreds of times.
# With STUB_FAIL the call with this line fails when it comes for the STUB_NTH
# time, with an output that looks good: only the exit code tells.
cat > "$WORK/stubs/bats" <<'STUB'
#!/bin/bash
filter=""; first=""; count=0
files=()
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--filter|--filter-tags|-j|--jobs|-F|--formatter|-o|--output|--report-formatter)
      if [ $# -lt 2 ]; then
        echo "bats option $1 has no value" >> "$STUB_CALLS.bad"
        exit 1
      fi
      case "$1" in
        -f|--filter) filter="$2" ;;
        # The tag every CI run leaves out is not a narrowing of the file.
        --filter-tags) [ "$2" = '!hardware-dependent' ] || filter="tags:$2" ;;
      esac
      shift 2 ;;
    -c|--count) count=1; shift ;;
    -*) shift ;;
    *) files+=("$1"); shift ;;
  esac
done
if [ "$count" -eq 1 ]; then echo 1; exit 0; fi
for file in ${files[@]+"${files[@]}"}; do
  [ -e "$file" ] || { echo "no such test file: $file"; exit 1; }
  line="$file	$filter	${GAIA_CI_MACOS_BASH32:-}"
  first="${first:-$line}"
  echo "$line" >> "$STUB_CALLS"
done
echo "$first" >> "$STUB_CALLS.first"
if [ -n "${STUB_FAIL:-}" ]; then
  if [ "$first" = "$STUB_FAIL" ] && [ "$(grep -cxF -e "$first" "$STUB_CALLS.first")" -eq "$STUB_NTH" ]; then
    # Let the calls that began before this one write their line first.
    [ -z "${STUB_WAIT:-}" ] || sleep "$STUB_WAIT"
    echo failed >> "$STUB_CALLS.first"
    printf '1..1\nok 1 stand-in\n'
    exit 1
  fi
elif [ -n "${STUB_TAP:-}" ] && [ "$(($(wc -l < "$STUB_CALLS.first")))" -ge "${STUB_FROM:-1}" ]; then
  printf '%s\n' "$STUB_TAP"
  exit "${STUB_RC:-0}"
fi
printf '1..1\nok 1 stand-in\n'
STUB

cat > "$WORK/stubs/brew" <<'STUB'
#!/bin/bash
[ "${1:-}" != "--prefix" ] || echo "$STUB_PREFIX"
STUB

printf '#!/bin/bash\necho Darwin\n' > "$WORK/stubs/uname"
for tool in python3 pip pip3 npm curl sudo; do
  printf '#!/bin/bash\nexit 0\n' > "$WORK/stubs/$tool"
done
printf '#!/bin/bash\nexit 0\n' > "$WORK/prefix/bin/flock"
[ "${STUB_FLOCK:-}" != "1" ] || cp "$WORK/prefix/bin/flock" "$WORK/stubs/flock"
chmod +x "$WORK"/stubs/* "$WORK/prefix/bin/flock"

# --- reading the workflow ---

query() { jq -r "$@" "$WORK/workflow.json"; }

# The macOS jobs that the collecting job waits for.
macos_jobs() {
  query --arg c "$COLLECTOR" '
    (.jobs[$c].needs // []) as $n
    | (if ($n | type) == "array" then $n else [$n] end)[] as $j
    | select((.jobs[$j]["runs-on"] // "") | tostring | startswith("macos"))
    | $j'
}

# Print why a failure or a skip of this job would go unnoticed, if so.
job_problem() {
  query --arg j "$1" --arg ok "$DOCS_ONLY_CONDITION" '
    .jobs[$j]
    | if .["continue-on-error"] then "has continue-on-error"
      elif (.if != null and .if != $ok) then "has the condition: \(.if)"
      else empty end'
}

# Numbers of the steps that always run and that start tests outside of a comment:
# with bats, a component or a part of the table.
test_steps() {
  query --arg j "$1" '
    .jobs[$j].steps // [] | to_entries[]
    | select(.value.run != null and .value.if == null
             and (.value["continue-on-error"] | not)
             and (.value.shell == null or .value.shell == "bash"))
    | select(.value.run | gsub("(^|\n)[ \t]*#[^\n]*"; "\n")
             | test("(^|[^A-Za-z0-9_./-])bats[ \t]|run-component-tests|macos-bash32-part\\.sh run"))
    | .key'
}

# The numbers of the parts of a job; a job without a matrix is one part.
parts_of() { query --arg j "$1" '.jobs[$j].strategy.matrix.part // [1] | .[]'; }

# Stop at a matrix whose parts this check would not see all.
need_plain_matrix() {
  local job
  for job in "$@"; do
    [ "$(query --arg j "$job" '
      .jobs[$j].strategy.matrix
      | . == null or (type == "object" and keys == ["part"]
          and (.part | type == "array" and length > 0 and length == (unique | length)
               and all(.[]; type == "number")))')" = "true" ] \
      || cannot "job $job: the matrix must be one list named part, with numbers, without include or exclude"
  done
}

# --- running the steps with the stand-ins ---

# prepare_step <job> <number> <part> — write the commands and the variables of
# the step to $WORK/<job>.<number>.<part>.sh and .env, once.
prepare_step() {
  local base="$WORK/$1.$2.$3"
  [ ! -f "$base.sh" ] || return 0
  query --arg j "$1" --argjson n "$2" --arg part "$3" '
    def fill($total): tostring
      | gsub("\\$\\{\\{ *matrix\\.part *\\}\\}"; $part)
      | gsub("\\$\\{\\{ *strategy\\.job-total *\\}\\}"; $total);
    (.jobs[$j].strategy.matrix.part // [1] | length | tostring) as $total
    | ((.env // {}) + (.jobs[$j].env // {}) + (.jobs[$j].steps[$n].env // {})
       | to_entries[] | "\(.key)=\(.value | fill($total))"),
      "commands:",
      (.jobs[$j].steps[$n].run | fill($total))' > "$base.all"
  awk -v base="$base" '
    commands { print > (base ".sh"); next }
    $0 == "commands:" { commands = 1; next }
    { print > (base ".env") }' "$base.all"
}

# run_step <job> <number> <part> <file for the calls> — returns the exit code
# of the step.
run_step() {
  local base="$WORK/$1.$2.$3" line rc=0
  local vars=()
  prepare_step "$1" "$2" "$3"
  if [ -f "$base.env" ]; then
    while IFS= read -r line; do vars+=("$line"); done < "$base.env"
  fi
  # `cat` ends when nobody holds the pipe any more, so a call in the background
  # is waited for. Descriptor 8 holds it even when that call has its output
  # sent elsewhere.
  (
    cd "$ROOT"
    exec env -i PATH="$WORK/stubs:$WORK/tools" HOME="$WORK/tmp" TMPDIR="$WORK/tmp" \
      CI=true GITHUB_ACTIONS=true RUNNER_OS=macOS GITHUB_EVENT_NAME=pull_request \
      GITHUB_ENV="$WORK/tmp/env" GITHUB_PATH="$WORK/tmp/path" GITHUB_OUTPUT="$WORK/tmp/output" \
      STUB_CALLS="$4" STUB_PREFIX="$WORK/prefix" \
      STUB_FAIL="${STUB_FAIL:-}" STUB_NTH="${STUB_NTH:-}" STUB_WAIT="${STUB_WAIT:-}" \
      STUB_TAP="${STUB_TAP:-}" STUB_RC="${STUB_RC:-0}" STUB_FROM="${STUB_FROM:-1}" \
      ${vars[@]+"${vars[@]}"} /bin/bash -e "$base.sh" 8>&1
  ) < /dev/null 2>&1 | cat || rc="${PIPESTATUS[0]}"
  return "$rc"
}

stop_at_bad_call() {
  [ ! -f "$1.bad" ] || cannot "$(head -1 "$1.bad")"
}

# Test files as repository paths: strip the root and resolve `x/../`.
relative() { sed -e "s#^$ROOT/##" -e 's#[^/	]*/\.\./##g'; }

if [ "$MODE" = "simulate" ]; then
  [ "$(query --arg j "$SIM_JOB" '.jobs | has($j)')" = "true" ] || cannot "no job named $SIM_JOB"
  steps="$(test_steps "$SIM_JOB")"
  [ -n "$steps" ] || cannot "job $SIM_JOB has no step that runs tests"
  need_plain_matrix "$SIM_JOB"
  parts="$(parts_of "$SIM_JOB")"
  if [ -n "$SIM_PART" ]; then
    grep -qxF -e "$SIM_PART" <<< "$parts" || cannot "job $SIM_JOB has no part $SIM_PART"
    parts="$SIM_PART"
  fi
  rc=0
  : > "$WORK/calls"
  for part in $parts; do
    for step in $steps; do
      run_step "$SIM_JOB" "$step" "$part" "$WORK/calls" || { rc=1; break 2; }
    done
  done
  stop_at_bad_call "$WORK/calls"
  relative < "$WORK/calls" | sed "s#^#CALL$TAB#"
  exit "$rc"
fi

[ "$MODE" = "print" ] || [ -f "$LIST" ] || cannot "list not found: $LIST"

errors=0
problem() { printf '%s: ERROR: %s\n' "$ME" "$1" >&2; errors=$((errors + 1)); }

# show <entry in the format of the list> — the same for a message.
show() {
  case "$1" in
    *"$TAB"*) printf '%s (only the tests matching: %s)' "${1%%"$TAB"*}" "${1#*"$TAB"}" ;;
    *)        printf '%s' "$1" ;;
  esac
}

jobs="$(macos_jobs)"
# shellcheck disable=SC2086  # one word for each job
need_plain_matrix $jobs
[ -n "$jobs" ] || problem "the job $COLLECTOR waits for no macOS job, so no test file counts as run"

: > "$WORK/run.all"
for job in $jobs; do
  why="$(job_problem "$job")"
  if [ -n "$why" ]; then
    problem "job $job $why; its test files do not count as run"
    continue
  fi
  : > "$WORK/$job.entries"
  for part in $(parts_of "$job"); do
    calls="$WORK/$job.$part.calls"
    : > "$calls"
    for step in $(test_steps "$job"); do
      if ! run_step "$job" "$step" "$part" "$calls" > "$WORK/out"; then
        problem "step $((step + 1)) of job $job stops early: $(tail -1 "$WORK/out")"
      fi
      stop_at_bad_call "$calls"
    done
    [ -s "$calls" ] || problem "job $job: no test file runs in part $part"
    # Part, then the entry in the format of the list.
    relative < "$calls" | awk -F '\t' -v part="$part" '
      { entry = $1 ($2 == "" ? "" : "\t" $2) }
      !(entry in seen) { seen[entry]; print part "\t" entry }' >> "$WORK/$job.entries"
  done
  cut -f 2- "$WORK/$job.entries" >> "$WORK/run.all"
  [ "$job" != "$RACE" ] || continue
  while IFS="$TAB" read -r parts entry; do
    problem "$(show "$entry") runs in more than one part of $job: $parts"
  done < <(awk '
    { part = $1; sub(/^[^\t]*\t/, ""); parts[$0] = parts[$0] (parts[$0] == "" ? "" : ", ") part }
    END { for (entry in parts) if (parts[entry] ~ /,/) print parts[entry] "\t" entry }' \
    "$WORK/$job.entries" | sort -t "$TAB" -k2)
done

sort -u "$WORK/run.all" > "$WORK/run"

if [ "$MODE" = "print" ]; then
  cat "$WORK/run"
  [ "$errors" -eq 0 ] || exit 1
  exit 0
fi

collector_tests="$(test_steps "$COLLECTOR")"
[ -z "$collector_tests" ] \
  || problem "the job $COLLECTOR calls bats; it only collects results, move the line to a macOS job"

{ grep -v -e '^[[:space:]]*#' -e '^[[:space:]]*$' "$LIST" || true; } | sort -u > "$WORK/listed"
[ -s "$WORK/listed" ] || cannot "the list is empty: $LIST"

while IFS= read -r entry; do
  [ -f "$ROOT/${entry%%"$TAB"*}" ] \
    || problem "$(show "$entry") is on the list but not in the repository"
done < "$WORK/listed"
while IFS= read -r entry; do
  problem "$(show "$entry") is on the list but no macOS bash 3.2 job runs it"
done < <(comm -23 "$WORK/listed" "$WORK/run")
while IFS= read -r entry; do
  problem "$(show "$entry") runs in a macOS bash 3.2 job but is not on the list; add it to $(basename "$LIST")"
done < <(comm -13 "$WORK/listed" "$WORK/run")

# --- does a failure of each call stop its step? ---

# stops <job> <step> <part> <line of the call> <its number> <calls file> — true
# when the step fails and starts nothing after this call has failed.
stops() {
  rm -f "$6" "$6.first"
  if STUB_FAIL="$4" STUB_NTH="$5" run_step "$1" "$2" "$3" "$6" > /dev/null; then return 1; fi
  [ "$(tail -1 "$6.first" 2> /dev/null)" = failed ] && return 0
  # A call that began earlier, in the background, may only have written its line
  # late. Look again and give it time.
  [ -z "${STUB_WAIT:-}" ] || return 1
  STUB_WAIT=0.5 stops "$@"
}

# ignored_failures <job> <part> — print the files whose failure is ignored.
ignored_failures() {
  local step line nth calls="$WORK/$1.$2.try"
  for step in $(test_steps "$1"); do
    # Empty, because a step may run nothing in this part.
    : > "$calls.first"
    run_step "$1" "$step" "$2" "$calls" > /dev/null || return 1
    # Which calls must fail: the number among identical ones, then the call.
    awk '
      { if (!n[$0]++) order[++k] = $0 }
      END {
        for (i = 1; i <= k; i++) {
          print 1 "\t" order[i]
          if (n[order[i]] > 1) print n[order[i]] "\t" order[i]
        }
      }' "$calls.first" > "$calls.todo"
    while IFS= read -r line; do
      nth="${line%%"$TAB"*}"
      line="${line#*"$TAB"}"
      stops "$1" "$step" "$2" "$line" "$nth" "$calls" \
        || printf '%s\n' "${line%%"$TAB"*}" | relative
    done < "$calls.todo"
  done
}

if [ "$errors" -eq 0 ]; then
  # Side by side, because this is most of the work. Every part must write its
  # last line: a part that broke must not look like one without a problem.
  for job in $jobs; do
    for part in $(parts_of "$job"); do
      { ignored_failures "$job" "$part" && echo complete; } > "$WORK/$job.$part.ignored" &
    done
  done
  wait
  for job in $jobs; do
    for part in $(parts_of "$job"); do
      ignored="$WORK/$job.$part.ignored"
      [ "$(tail -1 "$ignored")" = complete ] || cannot "job $job, part $part: a test step does not run twice"
      while IFS= read -r file; do
        [ "$file" = complete ] || echo "$file" >> "$WORK/$job.ignored"
      done < "$ignored"
    done
    [ -f "$WORK/$job.ignored" ] || continue
    while IFS= read -r file; do
      problem "a failure of $file is ignored in job $job"
    done < <(sort -u "$WORK/$job.ignored")
  done
fi

if [ "$errors" -gt 0 ]; then
  printf '%s: %s problem(s). Restore the test file, or change the list on purpose.\n' "$ME" "$errors" >&2
  exit 1
fi
printf '%s: OK: all %s entries of the list run on macOS bash 3.2\n' "$ME" "$(($(wc -l < "$WORK/listed")))"
