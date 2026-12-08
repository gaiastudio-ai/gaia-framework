#!/usr/bin/env bash
# adapters/robot-framework/run.sh — contract entry for the Robot Framework runner.
#
#   run.sh --input <file-list> [--config <argument-file>] [--output <path>]
#          [--runtime-profile subprocess|container|network] [--timeout <seconds>]
#          [--target-url <url>]
#
# Runs `robot` on the .robot files named in --input (else on the suites named
# in the --config argument file, else on tests/acceptance/ or tests/robot/),
# writing results to a private output directory, then reads output.xml and emits the canonical
# analysis-results fragment on stdout (or to --output):
#
#   { "name": "robot-framework",
#     "status": "passed" | "failed" | "errored",
#     "findings": [ { rule, severity, file, line, message, blocking }, ... ],
#     "counts": { passed, failed, skipped } }
#
# --config is passed to robot as --argumentfile (tags, variables, listeners).
# --target-url is passed as the robot variable BASE_URL.
#
# Exit codes:
#   0   — all tests passed
#   2   — one or more tests failed
#   1   — adapter error (bad input, no suites found, robot wrote no results,
#         unreadable output)
#   127 — robot not on PATH

set -euo pipefail
LC_ALL=C
export LC_ALL

NAME="robot-framework"
INPUT=""
CONFIG=""
OUTPUT=""
TARGET_URL=""
# shellcheck disable=SC2034  # parsed for the canonical flag-form interface
RUNTIME_PROFILE="subprocess"
# shellcheck disable=SC2034
TIMEOUT=900

# shellcheck disable=SC2034  # RUNTIME_PROFILE/TIMEOUT parsed but unused (canonical flag-form interface).
while [ "$#" -gt 0 ]; do
  case "$1" in
    --input) INPUT="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --runtime-profile) RUNTIME_PROFILE="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    --target-url) TARGET_URL="$2"; shift 2 ;;
    -h|--help)
      cat <<EOF
adapters/robot-framework/run.sh — contract entry for Robot Framework.
Usage:
  run.sh --input <file-list> [--config <argument-file>] [--output <path>]
         [--runtime-profile subprocess|container|network] [--timeout <seconds>]
         [--target-url <url>]
EOF
      exit 0 ;;
    *) echo "run.sh: unknown arg: $1" >&2; exit 1 ;;
  esac
done

[ -n "$INPUT" ] || { echo "run.sh: --input required" >&2; exit 1; }
[ -r "$INPUT" ] || { echo "run.sh: input file not readable: $INPUT" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "run.sh: jq is required but not on PATH" >&2; exit 1; }

emit_fragment() {
  if [ -n "$OUTPUT" ]; then
    printf '%s\n' "$1" > "$OUTPUT"
  else
    printf '%s\n' "$1"
  fi
}

TARGETS=()
while IFS= read -r path; do
  case "$path" in
    *.robot) TARGETS+=("$path") ;;
  esac
done < "$INPUT"

errored() {
  echo "run.sh: $1" >&2
  emit_fragment "$(jq -nc --arg name "$NAME" --arg err "$1" \
    '{name: $name, status: "errored", findings: [], error_detail: $err,
      counts: {passed: 0, failed: 0, skipped: 0}}')"
  exit 1
}

# This is a project-scope adapter: callers such as /gaia-test-e2e pass a
# placeholder file list. Without .robot files in the list, the suites come
# from the argument file (--config), else from tests/acceptance/ or
# tests/robot/ under the working directory. Finding none is an error, never
# a silent pass.
if [ "${#TARGETS[@]}" -eq 0 ] && [ -z "$CONFIG" ]; then
  for d in tests/acceptance tests/robot; do
    if [ -d "$d" ]; then TARGETS+=("$d"); break; fi
  done
  if [ "${#TARGETS[@]}" -eq 0 ]; then
    errored "no Robot Framework suites found (list .robot files, name them in a --config argument file, or add tests/acceptance/)"
  fi
fi

if ! command -v robot >/dev/null 2>&1; then
  echo "run.sh: robot not found on PATH (install with: pip install robotframework)" >&2
  exit 127
fi

OUTDIR="$(mktemp -d "${TMPDIR:-/tmp}/robot-framework-adapter.XXXXXX")"
trap 'rm -rf "$OUTDIR"' EXIT

ROBOT_ARGS=(--outputdir "$OUTDIR" --output output.xml --report NONE --log NONE)
if [ -n "$CONFIG" ]; then
  ROBOT_ARGS+=(--argumentfile "$CONFIG")
fi
if [ -n "$TARGET_URL" ]; then
  ROBOT_ARGS+=(--variable "BASE_URL:$TARGET_URL")
fi

robot_rc=0
if [ "${#TARGETS[@]}" -gt 0 ]; then
  ROBOT_ARGS+=("${TARGETS[@]}")
fi
robot "${ROBOT_ARGS[@]}" >"$OUTDIR/console.log" 2>&1 || robot_rc=$?

if [ ! -s "$OUTDIR/output.xml" ]; then
  errored "robot exited rc=$robot_rc without writing output.xml"
fi

# Robot Framework runs on Python, so python3 is present wherever robot is.
command -v python3 >/dev/null 2>&1 || errored "python3 is required to read output.xml"

# Each test's own <status> is its direct child; the source file comes from
# the nearest enclosing suite. Prints one JSON object with counts and the
# failed tests.
parsed="$(python3 -I -B - "$OUTDIR/output.xml" <<'PY'
import json
import sys
import xml.etree.ElementTree as ET

counts = {"passed": 0, "failed": 0, "skipped": 0}
findings = []

def walk(node, source):
    if node.tag == "suite":
        source = node.get("source") or source
    if node.tag == "test":
        status = node.find("status")
        state = status.get("status") if status is not None else "FAIL"
        if state == "PASS":
            counts["passed"] += 1
        elif state == "SKIP":
            counts["skipped"] += 1
        else:
            counts["failed"] += 1
            detail = (status.text or "").strip() if status is not None else ""
            message = node.get("name", "")
            if detail:
                message += ": " + detail
            try:
                line = int(node.get("line") or 0)
            except ValueError:
                line = 0
            findings.append({
                "rule": "ROBOT-TEST-FAIL",
                "severity": "error",
                "file": source or "",
                "line": line,
                "message": message,
                "blocking": True,
            })
        return
    for child in node:
        walk(child, source)

try:
    walk(ET.parse(sys.argv[1]).getroot(), "")
except ET.ParseError as exc:
    sys.stderr.write("cannot parse output.xml: %s\n" % exc)
    sys.exit(1)
print(json.dumps({"counts": counts, "findings": findings}))
PY
)" || errored "could not read output.xml"

failed="$(printf '%s' "$parsed" | jq '.counts.failed')"
status_str="passed"
[ "$failed" -eq 0 ] || status_str="failed"

emit_fragment "$(printf '%s' "$parsed" | jq -c --arg name "$NAME" --arg status "$status_str" \
  '{name: $name, status: $status, findings: .findings, counts: .counts}')"

if [ "$failed" -gt 0 ]; then
  exit 2
fi
exit 0
