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
# taken is therefore not counted. Nothing is installed and no test runs.
#
# A step counts only when a failure in it blocks a merge:
#   - its job runs on macOS and the collecting job `macos-bash32` needs it
#   - the job has no condition except the docs-only one
#   - neither the job nor the step has `continue-on-error`
#   - the step has no `if:`
#
# The comparison goes both ways: a listed file that does not run and a file
# that runs without being listed are both errors, because an unlisted file
# could be lost later without anybody noticing.
#
# Usage:
#   check-macos-bash32-tests.sh [--root DIR] [--workflow FILE] [--list FILE]
#   check-macos-bash32-tests.sh --print        print what the jobs run, in the
#                                              format of the list
#   check-macos-bash32-tests.sh --simulate JOB run the test steps of one job
#                                              with the stand-in, show their
#                                              output, then one line per call:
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
DOCS_ONLY_CONDITION="needs.diff-classify.outputs.change_type != 'docs-only'"
TAB="$(printf '\t')"

cannot() { printf '%s: cannot check: %s\n' "$ME" "$1" >&2; exit 2; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
WORKFLOW=""
LIST=""
MODE="check"
SIM_JOB=""
while [ $# -gt 0 ]; do
  case "$1" in
    --root|--workflow|--list|--simulate)
      [ $# -ge 2 ] && [ -n "$2" ] || cannot "$1 needs a value"
      case "$1" in
        --root)     ROOT="$2" ;;
        --workflow) WORKFLOW="$2" ;;
        --list)     LIST="$2" ;;
        --simulate) MODE="simulate"; SIM_JOB="$2" ;;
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
CALLS="$WORK/calls"
: > "$CALLS"
yq -o=json '.' "$WORKFLOW" > "$WORK/workflow.json" 2>"$WORK/err" \
  || cannot "workflow is not valid YAML: $(head -1 "$WORK/err")"

# --- the stand-ins ---

# The system tools without flock: the jobs refuse to start their fallback
# tests when flock is there, and most Linux hosts have it.
ln -s /usr/bin/* "$WORK/tools/" 2>/dev/null || true
ln -s /bin/* "$WORK/tools/" 2>/dev/null || true
rm -f "$WORK/tools/flock"

cat > "$WORK/stubs/bats" <<'STUB'
#!/bin/bash
filter=""; files=""
while [ $# -gt 0 ]; do
  case "$1" in
    -f|--filter) filter="$2"; shift 2 ;;
    --filter-tags)
      # The tag every CI run leaves out is not a narrowing of the file.
      [ "$2" = '!hardware-dependent' ] || filter="tags:$2"
      shift 2 ;;
    -j|--jobs|-F|--formatter|-o|--output|--report-formatter) shift 2 ;;
    -*) shift ;;
    *) files="$files$1
"; shift ;;
  esac
done
while IFS= read -r file; do
  [ -n "$file" ] || continue
  [ -e "$file" ] || { echo "no such test file: $file"; exit 1; }
  printf '%s\t%s\t%s\n' "$file" "$filter" "${GAIA_CI_MACOS_BASH32:-}" >> "$STUB_CALLS"
done <<FILES
$files
FILES
echo call >> "$STUB_CALLS.count"
number="$(($(wc -l < "$STUB_CALLS.count")))"
if [ -n "${STUB_TAP:-}" ] && [ "$number" -ge "${STUB_FROM:-1}" ]; then
  printf '%s\n' "$STUB_TAP"
  exit "${STUB_RC:-0}"
fi
printf '1..1\nok 1 stand-in\n'
STUB

cat > "$WORK/stubs/brew" <<'STUB'
#!/bin/bash
[ "${1:-}" != "--prefix" ] || echo "$STUB_PREFIX"
STUB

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

# Numbers of the steps that call bats outside of a comment and that always run.
test_steps() {
  query --arg j "$1" '
    .jobs[$j].steps // [] | to_entries[]
    | select(.value.run != null and .value.if == null
             and (.value["continue-on-error"] | not)
             and (.value.shell == null or .value.shell == "bash"))
    | select(.value.run | gsub("(^|\n)[ \t]*#[^\n]*"; "\n")
             | test("(^|[^A-Za-z0-9_./-])bats[ \t]|run-component-tests"))
    | .key'
}

# --- running the steps with the stand-ins ---

# run_step <job> <number> — returns the exit code of the step.
run_step() {
  local line rc=0
  local vars=()
  query --arg j "$1" --argjson n "$2" '.jobs[$j].steps[$n].run' > "$WORK/step.sh"
  while IFS= read -r line; do
    [ -z "$line" ] || vars+=("$line")
  done < <(query --arg j "$1" --argjson n "$2" '
    ((.env // {}) + (.jobs[$j].env // {}) + (.jobs[$j].steps[$n].env // {}))
    | to_entries[] | "\(.key)=\(.value)"')
  (
    cd "$ROOT"
    exec env -i PATH="$WORK/stubs:$WORK/tools" HOME="$WORK/tmp" TMPDIR="$WORK/tmp" \
      GITHUB_ENV="$WORK/tmp/env" GITHUB_PATH="$WORK/tmp/path" GITHUB_OUTPUT="$WORK/tmp/output" \
      STUB_CALLS="$CALLS" STUB_PREFIX="$WORK/prefix" \
      STUB_TAP="${STUB_TAP:-}" STUB_RC="${STUB_RC:-0}" STUB_FROM="${STUB_FROM:-1}" \
      ${vars[@]+"${vars[@]}"} /bin/bash -e "$WORK/step.sh"
  ) < /dev/null || rc=$?
  return "$rc"
}

# Test files as repository paths: strip the root and resolve `x/../`.
calls_relative() {
  sed -e "s#^$ROOT/##" -e 's#[^/	]*/\.\./##g' "$CALLS"
}

if [ "$MODE" = "simulate" ]; then
  [ "$(query --arg j "$SIM_JOB" '.jobs | has($j)')" = "true" ] || cannot "no job named $SIM_JOB"
  steps="$(test_steps "$SIM_JOB")"
  [ -n "$steps" ] || cannot "job $SIM_JOB has no step that runs tests"
  rc=0
  for step in $steps; do
    run_step "$SIM_JOB" "$step" 2>&1 || { rc=1; break; }
  done
  calls_relative | sed "s#^#CALL$TAB#"
  exit "$rc"
fi

[ "$MODE" = "print" ] || [ -f "$LIST" ] || cannot "list not found: $LIST"

errors=0
problem() { printf '%s: ERROR: %s\n' "$ME" "$1" >&2; errors=$((errors + 1)); }

jobs="$(macos_jobs)"
[ -n "$jobs" ] || problem "the job $COLLECTOR waits for no macOS job, so no test file counts as run"

for job in $jobs; do
  why="$(job_problem "$job")"
  if [ -n "$why" ]; then
    problem "job $job $why; its test files do not count as run"
    continue
  fi
  for step in $(test_steps "$job"); do
    if ! run_step "$job" "$step" > "$WORK/out" 2>&1; then
      problem "step $((step + 1)) of job $job stops early: $(tail -1 "$WORK/out")"
    fi
  done
done

calls_relative | awk -F '\t' '{ print ($2 == "" ? $1 : $1 "\t" $2) }' | sort -u > "$WORK/run"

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

show() {
  case "$1" in
    *"$TAB"*) printf '%s (only the tests matching: %s)' "${1%%"$TAB"*}" "${1#*"$TAB"}" ;;
    *)        printf '%s' "$1" ;;
  esac
}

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

if [ "$errors" -gt 0 ]; then
  printf '%s: %s problem(s). Restore the test file, or change the list on purpose.\n' "$ME" "$errors" >&2
  exit 1
fi
printf '%s: OK: all %s entries of the list run on macOS bash 3.2\n' "$ME" "$(($(wc -l < "$WORK/listed")))"
