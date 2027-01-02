#!/usr/bin/env bash
# adapters/cppcheck/run.sh — adapter contract for Cppcheck.
#
# Contract: run --input <file-list> --config <adapter-config> --output <fragment.json>
#               --runtime-profile {subprocess|container|network} --timeout {seconds}
#
# Runs cppcheck against the files in the list and maps its XML output
# into a deterministic analysis-results fragment. The message of a finding ends
# with its file and line. Of the list only C and C++ files are scanned, known by
# the endings in adapter.json. A file of these that cppcheck did not open makes
# the scan a failed one and is named.
#
# Exit codes:
#   0   — scan completed (findings may be present)
#   1   — scanner errored (infrastructure failure, or no readable report)
#   127 — cppcheck not found on PATH

set -euo pipefail
LC_ALL=C
export LC_ALL

INPUT=""
CONFIG=""
OUTPUT=""
RUNTIME_PROFILE="subprocess"
TIMEOUT=300

while [ "$#" -gt 0 ]; do
  case "$1" in
    --input) INPUT="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --runtime-profile) RUNTIME_PROFILE="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    -h|--help)
      cat <<EOF
adapters/cppcheck/run.sh — contract entry for Cppcheck.
Usage:
  run.sh --input <file-list> [--config <path>] [--output <path>]
         [--runtime-profile subprocess|container|network] [--timeout <seconds>]
EOF
      exit 0 ;;
    *) echo "run.sh: unknown arg: $1" >&2; exit 1 ;;
  esac
done

# Shared check: names the reason of a failed scan, and takes long reports.
_check_lib="$(cd "$(dirname "$0")" && pwd)/../../lib/scanner-report-check.sh"
[ -r "$_check_lib" ] || _check_lib="${GAIA_SCANNER_REPORT_LIB:-}"
[ -r "$_check_lib" ] || { echo "run.sh: scanner-report-check.sh not found" >&2; exit 1; }
# shellcheck source=SCRIPTDIR/../../lib/scanner-report-check.sh
. "$_check_lib"

[ -n "$INPUT" ] || { echo "run.sh: --input required" >&2; exit 1; }
[ -r "$INPUT" ] || { echo "run.sh: input file not readable: $INPUT" >&2; exit 1; }

# In the container the project lies in /workspace. cppcheck gets full names: it is
# started in another folder, because it would take a library file (std.cfg) out
# of the folder it is started in, and with one of the project it can find nothing.
scan_root="$(pwd)"
[ "$RUNTIME_PROFILE" != "container" ] || scan_root="/workspace"
scan_root="${scan_root%/}/"

endings="$(jq -r '.["file-extensions"][]' "$(dirname "$0")/adapter.json")"
[ -n "$endings" ] || { echo "run.sh: cppcheck: adapter.json names no file endings" >&2; exit 1; }

# Read targets from the file-list line by line (bash 3.2 compat).
TARGETS=()
while IFS= read -r _line || [ -n "$_line" ]; do
  for _ending in $endings; do
    case "$_line" in
      *"$_ending") ;;
      *) continue ;;
    esac
    case "$_line" in
      /*) TARGETS+=("$_line") ;;
      *) TARGETS+=("$scan_root${_line#./}") ;;
    esac
    break
  done
done < "$INPUT"

if [ "${#TARGETS[@]}" -eq 0 ]; then
  fragment="$(jq -nc '{name:"cppcheck",status:"not_applicable",reason:"no C or C++ files in file list",findings:[]}')"
  if [ -n "$OUTPUT" ]; then printf '%s\n' "$fragment" > "$OUTPUT"; else printf '%s\n' "$fragment"; fi
  exit 0
fi

WORK_TMP="$(mktemp -d -t cppcheck-scan-XXXXXX)"
trap 'rm -rf "${WORK_TMP:?}" 2>/dev/null || true' EXIT
mkdir "$WORK_TMP/start"

# cppcheck writes its report to stderr. In stdout stand some of its own errors
# and a line "Checking <file> ..." for each file it opens.
_run_native() {
  if ! command -v cppcheck >/dev/null 2>&1; then
    echo "cppcheck not found on PATH" >&2
    return 127
  fi
  (cd "$WORK_TMP/start" && cppcheck --xml "${TARGETS[@]}")
}

_run_docker() {
  local image="${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}"
  local code_root; code_root="$(pwd)"
  docker run --rm --network=none -w / \
    -v "${code_root}:/workspace:ro" \
    "$image" cppcheck --xml "${TARGETS[@]}"
}

rc=0
case "$RUNTIME_PROFILE" in
  container) _run_docker > "$WORK_TMP/out" 2> "$WORK_TMP/report" || rc=$? ;;
  *)         _run_native > "$WORK_TMP/out" 2> "$WORK_TMP/report" || rc=$? ;;
esac

# A file name can hold bytes that are no UTF-8. JSON cannot, and two such names
# would look the same, so each of these bytes is written as \ and three digits.
plain_bytes=0
jq -Rsj . < "$WORK_TMP/report" 2>/dev/null | cmp -s - "$WORK_TMP/report" || plain_bytes=1

# Reads the XML report (format 2) and writes one JSON object for each <error>.
# The first <location> is the place of the finding, the others say how it came to
# it. A finding of the whole run has no place and gets none. Ends with 1 when the
# report is not complete or an entry has no id, severity or text. What stands
# before the report, such as a note of docker, is passed over.
# shellcheck disable=SC2016  # the program is for awk
_CPPCHECK_READER='
  BEGIN { root = ENVIRON["SCAN_ROOT"]; for (i = 1; i < 256; i++) code[sprintf("%c", i)] = i }
  function plain(s,    out, n, name) {
    out = ""
    while ((n = index(s, "&")) > 0) {
      out = out substr(s, 1, n - 1); s = substr(s, n)
      if (!match(s, /^&#?[A-Za-z0-9]+;/)) { out = out "&"; s = substr(s, 2); continue }
      name = substr(s, 2, RLENGTH - 2)
      if (name == "lt") out = out "<"
      else if (name == "gt") out = out ">"
      else if (name == "amp") out = out "&"
      else if (name == "quot") out = out "\""
      else if (name == "apos") out = out "\047"
      else out = out "&" name ";"
      s = substr(s, RLENGTH + 1)
    }
    return out s
  }
  function json(s,    out, i, c, n) {
    if (!bytes && s !~ /[\\"\001-\037\177]/) return "\"" s "\""
    out = ""
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1); n = code[c]
      if (c == "\\" || c == "\"") out = out "\\" c
      else if (n < 32 || n == 127) out = out sprintf("\\u%04x", n)
      else if (bytes && n > 127) out = out sprintf("\\\\%03o", n)
      else out = out c
    }
    return "\"" out "\""
  }
  # The value of an attribute of the tag; has[name] tells whether it is there.
  function read_tag(tag,    name) {
    for (name in has) delete has[name]
    sub(/^<[a-z]+/, "", tag)
    while (match(tag, /^[ \t\r\n]+[A-Za-z_][A-Za-z0-9_.:-]*="[^"]*"/)) {
      name = substr(tag, 1, RLENGTH); tag = substr(tag, RLENGTH + 1)
      sub(/^[ \t\r\n]+/, "", name)
      has[substr(name, 1, index(name, "=") - 1)] = plain(substr(name, index(name, "=") + 2, length(name) - index(name, "=") - 2))
    }
    if (tag !~ /^[ \t\r\n]*\/?>$/) broken = 1
  }
  function finish(    text) {
    text = msg
    if (place != "") text = text " at " place
    printf "{\"id\":%s,\"severity\":\"%s\",\"message\":%s,\"source\":\"cppcheck\"}\n", json(id), level, json(text)
    open = 0
  }
  function take(tag) {
    if (tag ~ /^<error[ \t\r\n\/>]/) {
      if (open) broken = 1
      read_tag(tag); open = 1; place = ""
      id = has["id"]; msg = has["msg"]
      if (id == "" || msg == "" || has["severity"] == "") broken = 1
      level = has["severity"] == "error" ? "high" : has["severity"] == "warning" ? "medium" : "low"
      if (tag ~ /\/>$/) finish()
    } else if (tag ~ /^<location[ \t\r\n\/>]/) {
      if (!open) { broken = 1; return }
      read_tag(tag)
      if (place != "" || has["file"] == "") return
      place = has["file"]
      if (root != "" && index(place, root) == 1) place = substr(place, length(root) + 1)
      if (has["line"] ~ /^[0-9]+$/ && has["line"] + 0 > 0) place = place ":" has["line"]
    } else if (tag ~ /^<\/error[ \t\r\n]*>$/) {
      if (open) finish(); else broken = 1
    } else if (tag ~ /^<\/results[ \t\r\n]*>$/) {
      if (open) broken = 1
      ended = 1
    }
  }
  ended { next }
  {
    rest = rest $0 "\n"
    if (!started) {
      if (!match(rest, /<results[ \t\r\n>]/)) { rest = ""; next }
      rest = substr(rest, RSTART); started = 1
    }
    while (!ended && match(rest, /<[^"<>]*("[^"]*"[^"<>]*)*>/)) {
      tag = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH)
      take(tag)
    }
    # No tag is this long: stop instead of reading on for hours.
    if (length(rest) > 1000000) { broken = 1; exit }
  }
  END { exit (ended && !broken) ? 0 : 1 }
'
problem=""
findings="[]"
if SCAN_ROOT="$scan_root" awk -v bytes="$plain_bytes" "$_CPPCHECK_READER" "$WORK_TMP/report" > "$WORK_TMP/list" \
   && findings="$(jq -sc . "$WORK_TMP/list" 2>/dev/null)" && [ -n "$findings" ]; then
  [ "$rc" -eq 0 ] || problem="exit $rc"
else
  # Without a report that can be read to its end nothing shows a clean scan.
  findings="[]"
  problem="exit $rc, no valid report (the XML is missing, not complete or cannot be read)"
fi

# cppcheck passes over a name that it cannot open, for example one with a
# backslash or a link to nowhere, without a message and with exit 0.
if [ -z "$problem" ]; then
  printf 'Checking %s ...\n' "${TARGETS[@]}" > "$WORK_TMP/expected"
  awk 'FILENAME == ARGV[1] { opened[$0]; next } !($0 in opened)' "$WORK_TMP/out" "$WORK_TMP/expected" > "$WORK_TMP/left-out"
  if [ -s "$WORK_TMP/left-out" ]; then
    problem="$(SCAN_ROOT="$scan_root" awk '
      BEGIN { root = ENVIRON["SCAN_ROOT"] }
      NR > 10 { next }
      { name = substr($0, 10, length($0) - 13); if (index(name, root) == 1) name = substr(name, length(root) + 1)
        list = list (NR > 1 ? ", " : "") name }
      END { print "files not scanned: " NR " (" list (NR > 10 ? ", ..." : "") ")" }' "$WORK_TMP/left-out")"
  fi
fi

detail=""
exit_rc=0
if [ -n "$problem" ]; then
  # The reason stands in stdout, or in stderr when there is no report.
  grep -av -e '^Checking .*\.\.\.$' -e '^[0-9]*/[0-9]* files checked ' "$WORK_TMP/out" > "$WORK_TMP/why" || true
  grep -q '<results' "$WORK_TMP/report" || cat "$WORK_TMP/report" >> "$WORK_TMP/why"
  detail="$(scanner_detail "$problem" "$WORK_TMP/why")"
  exit_rc="$rc"
  [ "$exit_rc" -ne 0 ] || exit_rc=1
  echo "run.sh: cppcheck: $detail" >&2
fi
scanner_record "$rc" "$detail"

fragment="$(scanner_jq -nc \
  --arg name "cppcheck" \
  --argjson rc "$exit_rc" \
  --argjson findings "$findings" \
  --rawfile raw "$WORK_TMP/report" \
  --arg err "$detail" \
  '{name: $name, status: (if $rc == 0 then "passed" else "errored" end), findings: $findings, raw: $raw}
   + (if $err == "" then {} else {error_detail: $err} end)')"

if [ -n "$OUTPUT" ]; then
  printf '%s\n' "$fragment" > "$OUTPUT"
else
  printf '%s\n' "$fragment"
fi

exit "$exit_rc"
