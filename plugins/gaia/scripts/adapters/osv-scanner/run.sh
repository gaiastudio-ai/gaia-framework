#!/usr/bin/env bash
# adapters/osv-scanner/run.sh — adapter contract for OSV-Scanner.
#
# Contract: run --input <file-list> --config <adapter-config> --output <fragment.json>
#               --runtime-profile {subprocess|container|network} --timeout {seconds}
#
# Runs osv-scanner once over every folder that holds a lock file of the listed
# files and maps its JSON output into a deterministic analysis-results fragment.
#
# Exit 1 of osv-scanner means "vulnerabilities found" as well as "crashed", so
# only a valid report counts. Without one the scan is tried a second time with
# --no-call-analysis=all, because the call analysis is a known cause of crashes.
# Such a scan cannot tell whether vulnerable code is ever called; each of its
# findings says so. A lock file that was expected but not scanned is an error.
#
# Exit codes:
#   0   — scan completed (findings may be present), or not_applicable
#   1   — scanner errored, left no valid report, or left out a lock file
#         (not "findings found" — that is exit 0)
#   127 — osv-scanner not found on PATH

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
adapters/osv-scanner/run.sh — contract entry for OSV-Scanner.
Usage:
  run.sh --input <file-list> [--config <path>] [--output <path>]
         [--runtime-profile subprocess|container|network] [--timeout <seconds>]
EOF
      exit 0 ;;
    *) echo "run.sh: unknown arg: $1" >&2; exit 1 ;;
  esac
done

# Shared check: did the scanner finish and leave a valid report?
_check_lib="$(cd "$(dirname "$0")" && pwd)/../../lib/scanner-report-check.sh"
[ -r "$_check_lib" ] || _check_lib="${GAIA_SCANNER_REPORT_LIB:-}"
[ -r "$_check_lib" ] || { echo "run.sh: scanner-report-check.sh not found" >&2; exit 1; }
# shellcheck source=SCRIPTDIR/../../lib/scanner-report-check.sh
. "$_check_lib"

[ -n "$INPUT" ] || { echo "run.sh: --input required" >&2; exit 1; }
[ -r "$INPUT" ] || { echo "run.sh: input file not readable: $INPUT" >&2; exit 1; }

# Lock files that osv-scanner reads, tried with the pinned version.
_lockfile_names="package-lock.json yarn.lock pnpm-lock.yaml go.mod Cargo.lock Gemfile.lock composer.lock poetry.lock Pipfile.lock requirements.txt pom.xml"
_lockfile_names="$_lockfile_names gradle.lockfile buildscript-gradle.lockfile conan.lock mix.lock packages.lock.json pdm.lock pubspec.lock renv.lock"
# These mark a folder with dependencies too, but osv-scanner does not read them.
_unread_names="go.sum build.gradle build.gradle.kts"

SCAN_TMP="$(mktemp -d "${TMPDIR:-/tmp}/osv-scan-XXXXXX")"
trap 'rm -rf "${SCAN_TMP:?}" 2>/dev/null || true' EXIT

_has_lockfile() {
  local dir="$1"
  local lf
  for lf in $_lockfile_names $_unread_names; do
    [ -f "$dir/$lf" ] && return 0
  done
  return 1
}

# For every listed file, find the nearest folder with a lock file: its own
# folder or one above it. Each folder is kept once, in the order found.
_nl='
'
_cwd="$(pwd)"
_seen_dirs="$_nl"
FOUND_DIRS=()
while IFS= read -r _line; do
  [ -n "$_line" ] || continue
  _line="${_line#"$_cwd"/}"
  _line="${_line#./}"
  # Get the directory of this file. Handle root-level files (no /).
  d="${_line%/*}"
  [ "$d" = "$_line" ] && d="."

  # Walk up to the repo root ("."), checking each directory for lockfiles.
  # The loop must always reach "." even for single-component paths like
  # "src" (where ${d%/*} == d without a slash).
  while true; do
    if _has_lockfile "$d"; then
      case "$_seen_dirs" in
        *"$_nl$d$_nl"*) ;;
        *) _seen_dirs="$_seen_dirs$d$_nl"; FOUND_DIRS+=("$d") ;;
      esac
      break
    fi
    # Already at the root — stop.
    if [ "$d" = "." ]; then
      break
    fi
    parent="${d%/*}"
    # Single-component (no slash) or empty → move to root ".".
    if [ "$parent" = "$d" ] || [ -z "$parent" ]; then
      d="."
    else
      d="$parent"
    fi
  done
done < "$INPUT"

if [ "${#FOUND_DIRS[@]}" -eq 0 ]; then
  # No lockfiles found — not applicable. Emit a status fragment.
  fragment="$(jq -nc '{name:"osv-scanner",status:"not_applicable",reason:"no lockfiles found",findings:[]}')"
  if [ -n "$OUTPUT" ]; then printf '%s\n' "$fragment" > "$OUTPUT"; else printf '%s\n' "$fragment"; fi
  exit 0
fi

# The lock files that must have been scanned at the end. A folder that holds
# only files osv-scanner does not read expects those, so it is never clean.
_expected="$SCAN_TMP/expected"
_unread="$SCAN_TMP/unread"
: > "$_expected"
: > "$_unread"
SCAN_DIRS=()
for d in "${FOUND_DIRS[@]}"; do
  prefix="$d/"
  [ "$d" = "." ] && prefix=""
  readable=false
  for lf in $_lockfile_names; do
    if [ -f "$d/$lf" ]; then
      printf '%s\n' "$prefix$lf" >> "$_expected"
      readable=true
    fi
  done
  for lf in $_unread_names; do
    [ -f "$d/$lf" ] || continue
    if [ "$readable" = "false" ]; then
      printf '%s\n' "$prefix$lf" >> "$_expected"
    elif [ "$lf" != "go.sum" ] || [ ! -f "$d/go.mod" ]; then
      printf '%s\n' "$prefix$lf" >> "$_unread"
    fi
  done
  # The scan is recursive: leave out a folder inside another one.
  inside=false
  for other in "${FOUND_DIRS[@]}"; do
    [ "$other" != "$d" ] || continue
    if [ "$other" = "." ]; then inside=true; break; fi
    case "$d" in "$other"/*) inside=true; break ;; esac
  done
  [ "$inside" = "true" ] || SCAN_DIRS+=("$d")
done
sort -u -o "$_expected" "$_expected"
sort -u -o "$_unread" "$_unread"

_run_native() {
  if ! command -v osv-scanner >/dev/null 2>&1; then
    echo "osv-scanner not found on PATH" >&2
    return 127
  fi
  # Error output is captured separately to avoid merging progress into JSON.
  osv-scanner scan "$@" --format json --recursive -- "${SCAN_DIRS[@]}"
}

_run_docker() {
  local image="${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}"
  local targets=()
  local t
  for t in "${SCAN_DIRS[@]}"; do
    if [ "$t" = "." ]; then targets+=("/workspace"); else targets+=("/workspace/$t"); fi
  done
  docker run --rm --network=none \
    -v "${_cwd}:/workspace:ro" \
    "$image" osv-scanner scan "$@" --format json --recursive -- "${targets[@]}"
}

# _scan [<extra flag>]: one scan. Sets rc; report and error output in SCAN_TMP.
_scan() {
  rc=0
  case "$RUNTIME_PROFILE" in
    container) _run_docker "$@" > "$SCAN_TMP/report" 2> "$SCAN_TMP/err" || rc=$? ;;
    *)         _run_native "$@" > "$SCAN_TMP/report" 2> "$SCAN_TMP/err" || rc=$? ;;
  esac
}

_scan
if [ "$rc" -eq 127 ] && [ ! -s "$SCAN_TMP/report" ] && grep -q '^osv-scanner not found on PATH$' "$SCAN_TMP/err"; then
  echo "run.sh: osv-scanner not found on PATH" >&2
  scanner_record "$rc" "osv-scanner not found on PATH"
  exit 127
fi

call_analysis="default"
first_rc=null
first_detail=""
problem=""
if ! scanner_judge osv-scanner "$rc" "$SCAN_TMP/report" && [ "$SCANNER_NO_REPORT" = "true" ]; then
  # Second try. The first failure is recorded even when this one works.
  first_rc="$rc"
  first_detail="$(scanner_detail "$SCANNER_PROBLEM" "$SCAN_TMP/err")"
  call_analysis="off"
  _scan --no-call-analysis=all
  scanner_judge osv-scanner "$rc" "$SCAN_TMP/report" || true
fi
problem="$SCANNER_PROBLEM"

# Which lock files were scanned. The report names only those with findings;
# the error output has one line for each file.
{
  sed -n 's/^Scanned \(.*\) file and found [0-9][0-9]* packages\{0,1\}$/\1/p' "$SCAN_TMP/err"
  jq -r '.results[]? | .source.path? // empty' "$SCAN_TMP/report" 2>/dev/null || true
} | {
  phys="$(pwd -P)"
  while IFS= read -r _path; do
    [ "$RUNTIME_PROFILE" = "container" ] && _path="${_path#/workspace/}"
    _path="${_path#"$_cwd"/}"
    _path="${_path#"$phys"/}"
    printf '%s\n' "${_path#./}"
  done
} | sort -u > "$SCAN_TMP/scanned"

if [ "$SCANNER_NO_REPORT" = "false" ]; then
  _missing="$(comm -23 "$_expected" "$SCAN_TMP/scanned" | tr '\n' ' ' | sed 's/ $//')"
  if [ -n "$_missing" ]; then
    problem="${problem:-exit $rc}, lock files not scanned: $_missing"
  fi
fi

raw="$(cat "$SCAN_TMP/report")"

to_map="$raw"
[ "$SCANNER_NO_REPORT" = "false" ] || to_map=""

# Map osv-scanner JSON into findings[]. Each finding carries the
# affected package name so cross-source dedup can match on (package, id)
# rather than advisory id alone.
findings="$(printf '%s' "$to_map" | jq -c --arg ca "$call_analysis" '
  [(.results // [])[] | (.packages // [])[] | . as $pkg |
   ($pkg.vulnerabilities // [])[] |
   {
     id: (.id // "unknown"),
     package: ($pkg.package.name // ""),
     severity: (if (.database_specific.severity // "MODERATE") == "CRITICAL" then "critical"
                elif (.database_specific.severity // "MODERATE") == "HIGH" then "high"
                elif (.database_specific.severity // "MODERATE") == "MODERATE" then "medium"
                else "low" end),
     message: ((.summary // .id // "vulnerability detected")
               + (if $ca == "off" then " [scanned without call analysis: may be in code that is never called]" else "" end)),
     source: "osv-scanner"
   }]
' 2>/dev/null)" || findings=""
if [ -z "$findings" ]; then
  findings="[]"
  [ -n "$problem" ] || problem="exit $rc, the findings in the report cannot be read"
fi

detail=""
status="passed"
exit_rc=0
if [ -n "$problem" ]; then
  detail="$(scanner_detail "$problem" "$SCAN_TMP/err")"
  status="errored"
  exit_rc=1
  echo "run.sh: osv-scanner: $detail" >&2
fi

jq -nc --arg ca "$call_analysis" --argjson frc "$first_rc" --arg fd "$first_detail" \
  --rawfile exp "$_expected" --rawfile got "$SCAN_TMP/scanned" --rawfile un "$_unread" '
  def lines: split("\n") | map(select(length > 0));
  {call_analysis: $ca,
   first_failure: (if $fd == "" then null else {exit_code: $frc, detail: $fd} end),
   lockfiles_expected: ($exp | lines),
   lockfiles_scanned: ($got | lines),
   lockfiles_not_supported: ($un | lines)}' > "$SCAN_TMP/scan.json"
scanner_record "$rc" "$detail" "$SCAN_TMP/scan.json"

fragment="$(jq -nc \
  --arg name "osv-scanner" \
  --arg status "$status" \
  --argjson findings "$findings" \
  --arg raw "$raw" \
  --arg err "$detail" \
  '{name: $name, status: $status, findings: $findings, raw: $raw}
   + (if $err == "" then {} else {error_detail: $err} end)')"

if [ -n "$OUTPUT" ]; then
  printf '%s\n' "$fragment" > "$OUTPUT"
else
  printf '%s\n' "$fragment"
fi

exit "$exit_rc"
