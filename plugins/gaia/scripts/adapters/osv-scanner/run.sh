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
# findings says so. A lock file that was expected but not scanned is an error,
# also one of a kind that osv-scanner does not read. The table below says which
# files are lock files; a file with any other name is not noticed.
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

# Every lock file this adapter knows: <name> <kind of project> <how> [<way out>].
#   read         the pinned osv-scanner finds and reads it by its name
#   as:<format>  it reads the file when it is told the format
#   build        a build file, not read
#   no           a lock file, not read
# For the last two only a "read" file of the same kind in the same folder stands
# in. A lock file of another kind says nothing about their packages.
# <way out> is the file to add beside it; _way_out has the text. Files of tools
# that install no program libraries (Terraform, Helm, Nix, Bazel) are left out.
_lock_table='
package-lock.json           npm       read
yarn.lock                   npm       read
pnpm-lock.yaml              npm       read
npm-shrinkwrap.json         npm       as:package-lock.json
bun.lock                    npm       no    yarn.lock
bun.lockb                   npm       no    yarn.lock
deno.lock                   deno      no
requirements.txt            python    read
poetry.lock                 python    read
Pipfile.lock                python    read
pdm.lock                    python    read
requirements*.txt           python    as:requirements.txt
*-requirements.txt          python    as:requirements.txt
uv.lock                     python    no    requirements.txt
pylock.toml                 python    no    requirements.txt
pixi.lock                   conda     no
conda-lock.yml              conda     no
go.mod                      go        read
go.sum                      go        no    go.mod
Cargo.lock                  rust      read
Gemfile.lock                ruby      read
gems.locked                 ruby      as:Gemfile.lock
composer.lock               php       read
pom.xml                     maven     read
gradle.lockfile             gradle    read
buildscript-gradle.lockfile gradle    read
build.gradle                gradle    build gradle.lockfile
build.gradle.kts            gradle    build gradle.lockfile
packages.lock.json          dotnet    read
packages.config             dotnet    no
paket.lock                  dotnet    no
conan.lock                  cpp       read
mix.lock                    elixir    read
rebar.lock                  erlang    no
pubspec.lock                dart      read
renv.lock                   r         read
Podfile.lock                cocoapods no
Package.resolved            swift     no
Cartfile.resolved           carthage  no
cabal.project.freeze        haskell   no
stack.yaml.lock             haskell   no
cpanfile.snapshot           perl      no
luarocks.lock               lua       no
Manifest.toml               julia     no
shard.lock                  crystal   no
nimble.lock                 nim       no
'

SCAN_TMP="$(mktemp -d "${TMPDIR:-/tmp}/osv-scan-XXXXXX")"
trap 'rm -rf "${SCAN_TMP:?}" 2>/dev/null || true' EXIT

# _lock_files <dir>: one line for each known lock file in the folder:
# <how> <kind> <way out or -> <file name>. The first row that matches counts.
_lock_files() {
  local dir="$1" pattern kind how way f name done_names="/"
  while read -r pattern kind how way; do
    [ -n "$pattern" ] || continue
    # shellcheck disable=SC2231  # the pattern may hold a *
    for f in "$dir"/$pattern; do
      [ -f "$f" ] || continue
      name="${f##*/}"
      case "$done_names" in *"/$name/"*) continue ;; esac
      done_names="$done_names$name/"
      printf '%s %s %s %s\n' "$how" "$kind" "${way:--}" "$name"
    done
  done <<< "$_lock_table"
}

# _way_out <path> <file to add or ->: what the project can do.
_way_out() {
  local how=""
  case "$1" in
    uv.lock|*/uv.lock) how=" (uv export --format requirements-txt --output-file requirements.txt)" ;;
    bun.lock|*/bun.lock|bun.lockb|*/bun.lockb) how=" (bun install --yarn)" ;;
    build.gradle*|*/build.gradle*) how=" (Gradle dependency locking: gradle dependencies --write-locks)" ;;
  esac
  if [ "$2" = "-" ]; then
    printf '%s: osv-scanner does not read this file, and no other file that it reads is known for it. review.scanner_first_enabled: false turns off every scanner for the project, not only this one\n' "$1"
  else
    printf '%s: osv-scanner does not read this file. Put a %s with the same packages beside it, commit it and keep it up to date%s\n' "$1" "$2" "$how"
  fi
}

# For every listed file, find the nearest folder with a lock file that is read
# by its name: its own folder or one above it. Folders on the way with another
# known lock file count too. Each folder is kept once, in the order found.
_nl='
'
_cwd="$(pwd)"
_walked="$_nl"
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
    # The way up from here is known.
    case "$_walked" in *"$_nl$d$_nl"*) break ;; esac
    _walked="$_walked$d$_nl"
    _found="$(_lock_files "$d")"
    [ -z "$_found" ] || FOUND_DIRS+=("$d")
    case "$_nl$_found" in *"${_nl}read "*|*"${_nl}build "*) break ;; esac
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
  # No known lock file — not applicable. Emit a status fragment.
  fragment="$(jq -nc '{name:"osv-scanner",status:"not_applicable",reason:"no known lock file found",findings:[]}')"
  if [ -n "$OUTPUT" ]; then printf '%s\n' "$fragment" > "$OUTPUT"; else printf '%s\n' "$fragment"; fi
  exit 0
fi

# The lock files that must have been scanned at the end. A file that is not
# read belongs to them, unless another one stands in for it (see the table).
_expected="$SCAN_TMP/expected"
_unread="$SCAN_TMP/unread"
_ways="$SCAN_TMP/ways"
: > "$_expected"
: > "$_unread"
: > "$_ways"
SCAN_DIRS=()
AS_FORMATS=()
AS_FILES=()
for d in "${FOUND_DIRS[@]}"; do
  prefix="$d/"
  [ "$d" = "." ] && prefix=""
  _found="$(_lock_files "$d")"
  while read -r how kind way lf; do
    [ -n "$lf" ] || continue
    stand_in=false
    case "$how" in
      as:*) AS_FORMATS+=("${how#as:}"); AS_FILES+=("$prefix$lf") ;;
      no|build) case "$_nl$_found" in *"${_nl}read $kind "*) stand_in=true ;; esac ;;
    esac
    if [ "$stand_in" = "false" ]; then
      printf '%s\n' "$prefix$lf" >> "$_expected"
      case "$how" in no|build) _way_out "$prefix$lf" "$way" >> "$_ways" ;; esac
    elif [ "$lf" != "go.sum" ]; then
      printf '%s\n' "$prefix$lf" >> "$_unread"
    fi
  done <<< "$_found"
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
  local i=0
  while [ "$i" -lt "${#AS_FILES[@]}" ]; do
    set -- "$@" --lockfile "${AS_FORMATS[$i]}:${AS_FILES[$i]}"
    i=$((i + 1))
  done
  osv-scanner scan "$@" --format json --recursive -- "${SCAN_DIRS[@]}"
}

_run_docker() {
  local image="${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}"
  local targets=()
  local t i=0
  while [ "$i" -lt "${#AS_FILES[@]}" ]; do
    set -- "$@" --lockfile "${AS_FORMATS[$i]}:/workspace/${AS_FILES[$i]}"
    i=$((i + 1))
  done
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
  sed -n 's/^Scanned \(.*\) file\( as a [^ ]*\)\{0,1\} and found [0-9][0-9]* packages\{0,1\}$/\1/p' "$SCAN_TMP/err"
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

# A newer osv-scanner may read more than the table says.
comm -23 "$_unread" "$SCAN_TMP/scanned" > "$_unread.left" && mv "$_unread.left" "$_unread"
comm -23 "$_expected" "$SCAN_TMP/scanned" > "$SCAN_TMP/missing"
# Without a report nothing counts as scanned. When there is nothing in the
# folders that osv-scanner reads, that is the reason, and not a crash; the same
# when it says that it found nothing to scan.
_readable=true
[ "$(wc -l < "$_ways")" -lt "$(wc -l < "$_expected")" ] || _readable=false
! grep -q '^No package sources found' "$SCAN_TMP/err" || _readable=false
: > "$SCAN_TMP/remedy"
if [ -s "$SCAN_TMP/missing" ] && { [ "$SCANNER_NO_REPORT" = "false" ] || [ "$_readable" = "false" ]; }; then
  problem="${problem:-exit $rc}, lock files not scanned: $(tr '\n' ' ' < "$SCAN_TMP/missing" | sed 's/ $//')"
  while IFS= read -r _path; do
    awk -v p="$_path: " 'index($0, p) == 1' "$_ways" >> "$SCAN_TMP/remedy"
    if git check-ignore -q --no-index -- "$_path" 2>/dev/null; then
      printf '%s: a .gitignore rule covers this file, and osv-scanner leaves such files out. %s\n' \
        "$_path" "Take it out of .gitignore and commit it" >> "$SCAN_TMP/remedy"
    fi
  done < "$SCAN_TMP/missing"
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

scanner_jq -nc --arg ca "$call_analysis" --argjson frc "$first_rc" --arg fd "$first_detail" \
  --rawfile exp "$_expected" --rawfile got "$SCAN_TMP/scanned" --rawfile un "$_unread" \
  --rawfile rem "$SCAN_TMP/remedy" '
  def lines: split("\n") | map(select(length > 0));
  {call_analysis: $ca,
   first_failure: (if $fd == "" then null else {exit_code: $frc, detail: $fd} end),
   lockfiles_expected: ($exp | lines),
   lockfiles_scanned: ($got | lines),
   lockfiles_not_supported: ($un | lines),
   remedies: ($rem | lines)}' > "$SCAN_TMP/scan.json"
scanner_record "$rc" "$detail" "$SCAN_TMP/scan.json"

fragment="$(scanner_jq -nc \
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
