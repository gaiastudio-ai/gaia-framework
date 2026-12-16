#!/usr/bin/env bash
# adapters/robot-framework/run.sh — contract entry for the Robot Framework runner.
#
#   run.sh --input <file-list> [--config <argument-file>] [--output <path>]
#          [--runtime-profile subprocess] [--timeout <seconds>] [--target-url <url>]
#
# Runs `robot` on the .robot files named in --input (else on the suites named
# in the --config argument file, else on tests/acceptance/ or tests/robot/),
# writing results to a private output directory, then reads output.xml and
# emits the canonical analysis-results fragment on stdout (or to --output):
#
#   { "name": "robot-framework",
#     "status": "passed" | "failed" | "errored",
#     "findings": [ { rule, severity, file, line, message, blocking }, ... ],
#     "counts": { passed, failed, skipped } }
#
# Outcomes:
#   passed  — Robot exited 0 and output.xml holds at least one passed test
#             and no failures.
#   failed  — tests failed (one blocking finding per failed test), or every
#             test was skipped (one blocking ROBOT-NO-TESTS-RUN finding).
#             This is a successful collection: exit 0.
#   errored — anything else: Robot crashed, was interrupted, rejected its data
#             or options, timed out, wrote no or invalid output, wrote output
#             with no tests, or exited with a code that does not match the
#             results. Exit 1.
#
# --config is passed to robot as --argumentfile. It is executable project
# configuration (listeners, --pythonpath, libraries), not inert metadata. It
# may not set output locations: the adapter owns its private output directory.
# --target-url is passed as the robot variable BASE_URL.
#
# Environment and isolation: robot inherits the caller's environment,
# including any credentials in it, and suites, libraries and listeners can
# reach the network. This adapter does not isolate credentials or network
# access; run it only on suites you trust with that environment.
#
# Timeout: enforced with the shared bounded-execution helper (SIGTERM, then
# SIGKILL to the process group after a grace period). When no timeout
# mechanism is available the run fails closed.
#
# Exit codes:
#   0   — results collected (status passed or failed)
#   1   — adapter error (status errored)
#   127 — robot not on PATH

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
NAME="robot-framework"
INPUT=""
CONFIG=""
OUTPUT=""
TARGET_URL=""
RUNTIME_PROFILE="subprocess"
TIMEOUT=""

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
         [--runtime-profile subprocess] [--timeout <seconds>] [--target-url <url>]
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

errored() {
  echo "run.sh: $1" >&2
  emit_fragment "$(jq -nc --arg name "$NAME" --arg err "$1" \
    '{name: $name, status: "errored", findings: [], error_detail: $err,
      counts: {passed: 0, failed: 0, skipped: 0}}')"
  exit 1
}

# --- Validate options -------------------------------------------------------

case "$RUNTIME_PROFILE" in
  subprocess) ;;
  container|network)
    errored "runtime profile '$RUNTIME_PROFILE' is not supported by this adapter (subprocess only)" ;;
  *) errored "unknown runtime profile '$RUNTIME_PROFILE'" ;;
esac

if [ -z "$TIMEOUT" ]; then
  TIMEOUT="$(jq -r '."default-timeout-seconds" // empty' "$SCRIPT_DIR/adapter.json" 2>/dev/null || true)"
fi
case "$TIMEOUT" in
  ''|*[!0-9]*|0*) errored "timeout must be a positive whole number of seconds (got '$TIMEOUT')" ;;
esac

# An argument file may not set output locations or chain another argument
# file. Long options are checked as prefixes because Robot accepts unique
# abbreviations (--outputd means --outputdir).
if [ -n "$CONFIG" ]; then
  [ -r "$CONFIG" ] || errored "argument file not readable: $CONFIG"
  bad_opt="$(awk '
    BEGIN {
      n = split("--outputdir --output --log --report --xunit --debugfile --argumentfile", prot, " ")
    }
    {
      line = $0
      sub(/^[[:space:]]+/, "", line)
      if (line == "" || substr(line, 1, 1) == "#") next
      tok = line
      sub(/[[:space:]=].*$/, "", tok)
      if (substr(tok, 1, 2) == "--") {
        if (length(tok) < 3) next
        for (i = 1; i <= n; i++) {
          if (index(prot[i], tok) == 1) { print tok; exit }
        }
      } else if (tok ~ /^-[dolrxbA]/) {
        print tok; exit
      }
    }
  ' "$CONFIG")" || errored "could not read argument file: $CONFIG"
  if [ -n "$bad_opt" ]; then
    errored "argument file sets '$bad_opt'; the adapter owns the output location and argument files"
  fi
fi

# --- Resolve suites ---------------------------------------------------------

TARGETS=()
while IFS= read -r path; do
  case "$path" in
    *.robot) TARGETS+=("$path") ;;
  esac
done < "$INPUT"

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

# Robot Framework runs on Python, so python3 is present wherever robot is.
command -v python3 >/dev/null 2>&1 || errored "python3 is required to read output.xml"

# --- Bounded execution ------------------------------------------------------

if ! command -v timeout >/dev/null 2>&1 && ! command -v gtimeout >/dev/null 2>&1 \
   && ! command -v perl >/dev/null 2>&1; then
  errored "cannot enforce the timeout: none of timeout, gtimeout or perl is available"
fi
# shellcheck source=../../lib/exec-with-timeout.sh
. "$SCRIPT_DIR/../../lib/exec-with-timeout.sh"

OUTDIR="$(mktemp -d "${TMPDIR:-/tmp}/robot-framework-adapter.XXXXXX")"
trap 'rm -rf "$OUTDIR"' EXIT

ROBOT_ARGS=()
if [ -n "$CONFIG" ]; then
  ROBOT_ARGS+=(--argumentfile "$CONFIG")
fi
if [ -n "$TARGET_URL" ]; then
  ROBOT_ARGS+=(--variable "BASE_URL:$TARGET_URL")
fi
# Output options come after the argument file so they always apply.
ROBOT_ARGS+=(--outputdir "$OUTDIR" --output output.xml --report NONE --log NONE)
if [ "${#TARGETS[@]}" -gt 0 ]; then
  ROBOT_ARGS+=("${TARGETS[@]}")
fi

robot_rc=0
started=$SECONDS
exec_with_timeout "$TIMEOUT" robot "${ROBOT_ARGS[@]}" >"$OUTDIR/console.log" 2>&1 || robot_rc=$?
elapsed=$((SECONDS - started))

case "$robot_rc" in
  124|137)
    if [ "$elapsed" -ge "$TIMEOUT" ]; then
      errored "robot timed out after ${TIMEOUT}s and was stopped"
    fi ;;
esac
case "$robot_rc" in
  251) errored "robot printed help or version instead of running (exit 251)" ;;
  252) errored "robot rejected its test data or options (exit 252)" ;;
  253) errored "robot run was interrupted (exit 253)" ;;
  254|255) errored "robot failed unexpectedly (exit $robot_rc)" ;;
esac

if [ ! -s "$OUTDIR/output.xml" ]; then
  errored "robot exited rc=$robot_rc without writing output.xml"
fi

# --- Read output.xml --------------------------------------------------------

# Each test's own <status> is its direct child; the source file comes from
# the nearest enclosing suite. Prints one JSON object with counts and the
# failed tests, or exits 1 with the reason on stderr.
parse_err="$OUTDIR/parse.err"
parsed="$(python3 -I -B - "$OUTDIR/output.xml" 2>"$parse_err" <<'PY'
import json
import sys
import xml.etree.ElementTree as ET

counts = {"passed": 0, "failed": 0, "skipped": 0}
findings = []

def fail(msg):
    sys.stderr.write(msg + "\n")
    sys.exit(1)

def walk(node, source):
    if node.tag == "suite":
        source = node.get("source") or source
    if node.tag == "test":
        status = node.find("status")
        if status is None:
            fail("test %r has no status" % node.get("name", ""))
        state = status.get("status")
        if state == "PASS":
            counts["passed"] += 1
        elif state == "SKIP":
            counts["skipped"] += 1
        elif state == "FAIL":
            counts["failed"] += 1
            detail = (status.text or "").strip()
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
        else:
            fail("test %r has unknown status %r" % (node.get("name", ""), state))
        return
    for child in node:
        walk(child, source)

try:
    root = ET.parse(sys.argv[1]).getroot()
except ET.ParseError as exc:
    fail("cannot parse output.xml: %s" % exc)
if root.tag != "robot":
    fail("output.xml is not Robot Framework output (root element <%s>)" % root.tag)
walk(root, "")
if sum(counts.values()) == 0:
    fail("output.xml contains no tests")
print(json.dumps({"counts": counts, "findings": findings}))
PY
)" || errored "invalid results: $(tr '\n' ' ' < "$parse_err")"

passed="$(printf '%s' "$parsed" | jq '.counts.passed')"
failed="$(printf '%s' "$parsed" | jq '.counts.failed')"
skipped="$(printf '%s' "$parsed" | jq '.counts.skipped')"

# Robot exits with the number of failed tests (250 means 250 or more).
if [ "$robot_rc" -eq 250 ]; then
  [ "$failed" -ge 250 ] || errored "robot exit code 250 does not match $failed failed tests in output.xml"
elif [ "$robot_rc" -ne "$failed" ]; then
  errored "robot exit code $robot_rc does not match $failed failed tests in output.xml"
fi

if [ "$failed" -gt 0 ]; then
  status_str="failed"
  findings="$(printf '%s' "$parsed" | jq -c '.findings')"
elif [ "$passed" -eq 0 ]; then
  status_str="failed"
  findings="$(jq -nc --argjson s "$skipped" '[{
    rule: "ROBOT-NO-TESTS-RUN", severity: "error", file: "", line: 0,
    message: ("all \($s) tests were skipped; no test ran"), blocking: true}]')"
else
  status_str="passed"
  findings="[]"
fi

emit_fragment "$(printf '%s' "$parsed" | jq -c --arg name "$NAME" --arg status "$status_str" \
  --argjson findings "$findings" \
  '{name: $name, status: $status, findings: $findings, counts: .counts}')"
exit 0
