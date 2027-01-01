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
# Works with osv-scanner 1.7.4 and 2.x; the version decides the options.
#
# Only the JSON report shows what was scanned: the option for all packages names
# every package with its file. The error output also carries text of the scanned
# project, so it decides nothing. A file without packages is not in the report;
# it is scanned once alone, and only exit 128 ("no packages") counts.
#
# Exit codes:
#   0   — scan completed (findings may be present), or not_applicable
#   1   — scanner errored, left no valid report, left out a lock file, or has a
#         major version that is not known here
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
SECONDS=0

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
case "$TIMEOUT" in ''|*[!0-9]*) echo "run.sh: --timeout needs a number: $TIMEOUT" >&2; exit 1 ;; esac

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

_nl='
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
      # One line for each file: a line break in a name must not start another
      # one. No file has the changed name, so such a file is never scanned.
      name="${f##*/}"
      name="${name//$_nl/?}"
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
_cwd="$(pwd)"
_walked="$_nl"
FOUND_DIRS=()
while IFS= read -r _line || [ -n "$_line" ]; do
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
# <format> <path> of every expected file that osv-scanner can read.
_formats="$SCAN_TMP/formats"
: > "$_expected"
: > "$_unread"
: > "$_ways"
: > "$_formats"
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
      read)
        case "$lf" in *gradle.lockfile) format=gradle.lockfile ;; *) format="$lf" ;; esac
        printf '%s %s\n' "$format" "$prefix$lf" >> "$_formats" ;;
      as:*)
        AS_FORMATS+=("${how#as:}"); AS_FILES+=("$prefix$lf")
        printf '%s %s\n' "${how#as:}" "$prefix$lf" >> "$_formats" ;;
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

# Where the project lies for the scanner, and the time limit of a scan.
_root=""
[ "$RUNTIME_PROFILE" != "container" ] || _root="/workspace/"
_limit=()

# _osv <arguments>: one scan of osv-scanner, on this computer or in the
# container. With --version alone it only asks for the version.
_osv() {
  [ "$*" = --version ] || set -- scan --format json "${_options[@]}" "$@"
  if [ "$RUNTIME_PROFILE" = "container" ]; then
    ${_limit[@]+"${_limit[@]}"} docker run --rm --network=none \
      -v "${_cwd}:/workspace:ro" \
      "${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}" osv-scanner "$@"
  elif command -v osv-scanner >/dev/null 2>&1; then
    ${_limit[@]+"${_limit[@]}"} osv-scanner "$@"
  else
    echo "osv-scanner not found on PATH" >&2
    return 127
  fi
}

# 2.x has another name for the option and looks up the packages that a pom.xml
# or a requirements.txt brings in. For that it sends names to a second service,
# deps.dev; --no-resolve keeps it from that, and the lookup is the one of 1.7.4.
# Without a readable version the option of 1.x is used: 2.x refuses it, so that
# this is never taken for a scan.
_options=(--experimental-all-packages)
_version="$(_osv --version 2>/dev/null < /dev/null \
  | sed -n 's/^osv-scanner version: v\{0,1\}\([0-9][0-9A-Za-z.+-]*\).*$/\1/p')" || true
_version="${_version%%"$_nl"*}"
_major="${_version%%.*}"
case "$_major" in
  ''|1) ;;
  2) _options=(--all-packages --no-resolve) ;;
  *)
    _detail="osv-scanner $_version is not known here: only 1.x and 2.x are. Nothing was scanned. Install a 2.x version"
    echo "run.sh: $_detail" >&2
    scanner_record 1 "$_detail"
    fragment="$(jq -nc --arg d "$_detail" '{name: "osv-scanner", status: "errored", findings: [], error_detail: $d}')"
    if [ -n "$OUTPUT" ]; then printf '%s\n' "$fragment" > "$OUTPUT"; else printf '%s\n' "$fragment"; fi
    exit 1 ;;
esac

# _scan [<extra flag>]: scan all folders. Sets rc; report and error output in
# SCAN_TMP, apart from each other.
_scan() {
  local i=0 t targets=()
  while [ "$i" -lt "${#AS_FILES[@]}" ]; do
    set -- "$@" --lockfile "${AS_FORMATS[$i]}:$_root${AS_FILES[$i]}"
    i=$((i + 1))
  done
  for t in "${SCAN_DIRS[@]}"; do
    if [ -n "$_root" ] && [ "$t" = "." ]; then t="${_root%/}"; else t="$_root$t"; fi
    targets+=("$t")
  done
  rc=0
  _osv "$@" --recursive -- "${targets[@]}" > "$SCAN_TMP/report" 2> "$SCAN_TMP/err" || rc=$?
}

# _relative: paths from stdin as the file list has them.
_relative() {
  local p phys; phys="$(pwd -P)"
  while IFS= read -r p; do
    [ -z "$_root" ] || p="${p#"$_root"}"
    p="${p#"$_cwd"/}"
    p="${p#"$phys"/}"
    printf '%s\n' "${p#./}"
  done
}

# _scan_single: scan each file of the list "missing" alone. Those with exit 128
# hold no package; their names go to the list "empty". So does a go.mod with exit
# 0 and an empty report: 2.x reads the Go version in it and leaves that out. All
# these scans share the time limit of the adapter, less a part for writing the
# result.
_scan_single() {
  local line path left before bin="" one_rc
  bin="$(command -v timeout || command -v gtimeout)" || bin=""
  while IFS= read -r line; do
    path="${line#* }"
    grep -qxF -- "$path" "$SCAN_TMP/missing" || continue
    left=$((10#$TIMEOUT - 10#$TIMEOUT / 20 - 1 - SECONDS))
    if [ "$left" -le 0 ]; then _out_of_time=true; return 0; fi
    [ -z "$bin" ] || _limit=("$bin" "$left")
    one_rc=0
    before="$SECONDS"
    _osv --lockfile "${line%% *}:$_root$path" > "$SCAN_TMP/single" 2>/dev/null < /dev/null || one_rc=$?
    # Without a timeout command the clock tells it.
    [ "$SECONDS" -le "$((left + before))" ] || one_rc=124
    case "$one_rc" in
      128) printf '%s\n' "$path" >> "$SCAN_TMP/empty" ;;
      124) _out_of_time=true ;;
      0)
        if [ "$_major" = 2 ] && [ "${line%% *}" = go.mod ] \
          && jq -e '.results == []' "$SCAN_TMP/single" > /dev/null 2>&1; then
          printf '%s\n' "$path" >> "$SCAN_TMP/empty"
        fi ;;
    esac
  done < "$_formats"
}

_scan
if [ -z "$_root" ] && ! command -v osv-scanner >/dev/null 2>&1; then
  echo "run.sh: osv-scanner not found on PATH" >&2
  scanner_record "$rc" "osv-scanner not found on PATH"
  exit 127
fi

call_analysis="default"
first_rc=null
first_detail=""
problem=""
if ! scanner_judge osv-scanner "$rc" "$SCAN_TMP/report" && [ "$SCANNER_NO_REPORT" = "true" ] && [ "$rc" -ne 128 ]; then
  # Second try. The first failure is recorded even when this one works.
  first_rc="$rc"
  first_detail="$(scanner_detail "$SCANNER_PROBLEM" "$SCAN_TMP/err")"
  call_analysis="off"
  _scan --no-call-analysis=all
  scanner_judge osv-scanner "$rc" "$SCAN_TMP/report" || true
fi
problem="$SCANNER_PROBLEM"
# 2.x keeps the findings it has when the lookup breaks off, and then ends with
# exit 1 as after a full one. Only the error output tells it. Text of the
# project that looks like this line can stop a review, but never pass one.
if [ -z "$problem" ] && [ "$_major" = 2 ] && grep -q '^Error running vulnmatch/' "$SCAN_TMP/err"; then
  problem="exit $rc, the lookup of the packages broke off"
fi

# Which lock files were scanned (see the top). A path with a line break would
# read as two, so it does not count.
if [ "$SCANNER_NO_REPORT" = "false" ]; then
  jq -r '.results[].source.path? | select(type == "string" and (contains("\n") | not))' \
    "$SCAN_TMP/report" 2>/dev/null || true
fi | _relative | sort -u > "$SCAN_TMP/scanned"
comm -23 "$_expected" "$SCAN_TMP/scanned" > "$SCAN_TMP/missing"
: > "$SCAN_TMP/empty"
_out_of_time=false
if [ "$SCANNER_NO_REPORT" = "false" ] || [ "$rc" -eq 128 ]; then
  _scan_single
  sort -u -o "$SCAN_TMP/empty" "$SCAN_TMP/empty"
  sort -u -o "$SCAN_TMP/scanned" "$SCAN_TMP/scanned" "$SCAN_TMP/empty"
  comm -23 "$_expected" "$SCAN_TMP/scanned" > "$SCAN_TMP/missing"
fi
# Exit 128 leaves no report. When every file is known to hold no package, that
# is a finished scan.
nothing_inside=false
if [ "$rc" -eq 128 ] && [ "$SCANNER_NO_REPORT" = "true" ] && [ ! -s "$SCAN_TMP/missing" ]; then
  nothing_inside=true
  problem=""
fi

# Findings that a filter file of the project took out. The numbers come from the
# error output, so they are shown and nothing else.
filtered="$(sed -n 's/^Filtered \([0-9]\{1,9\}\) vulnerabilit[a-z]* from output$/\1/p' "$SCAN_TMP/err" | sort -n | tail -n 1)"
sed -n 's/^Loaded filter from: //p' "$SCAN_TMP/err" | _relative | sort -u \
  | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 }' > "$SCAN_TMP/filters"

# A newer osv-scanner may read more than the table says.
comm -23 "$_unread" "$SCAN_TMP/scanned" > "$_unread.left" && mv "$_unread.left" "$_unread"
# Without a report nothing counts as scanned. When there is nothing in the
# folders that osv-scanner reads, that is the reason, and not a crash; the same
# when it found no package (exit 128).
_readable=true
[ "$(wc -l < "$_ways")" -lt "$(wc -l < "$_expected")" ] || _readable=false
[ "$rc" -ne 128 ] || _readable=false
: > "$SCAN_TMP/remedy"
if [ -s "$SCAN_TMP/missing" ] && { [ "$SCANNER_NO_REPORT" = "false" ] || [ "$_readable" = "false" ]; }; then
  problem="${problem:-exit $rc}, lock files not scanned: $(tr '\n' ' ' < "$SCAN_TMP/missing" | sed 's/ $//')"
  [ "$_out_of_time" = "false" ] || problem="$problem (the time limit of ${TIMEOUT}s was reached)"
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
  [ -n "$problem" ] || [ "$nothing_inside" = "true" ] \
    || problem="exit $rc, the findings in the report cannot be read"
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
  --rawfile rem "$SCAN_TMP/remedy" --rawfile empty "$SCAN_TMP/empty" \
  --arg major "$_major" \
  --argjson fn "${filtered:-0}" --arg ff "$(scanner_error_tail "$SCAN_TMP/filters")" '
  def lines: split("\n") | map(select(length > 0));
  {call_analysis: $ca,
   first_failure: (if $fd == "" then null else {exit_code: $frc, detail: $fd} end),
   lockfiles_expected: ($exp | lines),
   lockfiles_scanned: ($got | lines),
   lockfiles_without_packages: ($empty | lines),
   lockfiles_not_supported: ($un | lines),
   filtered: (if $fn == 0 then null else {count: $fn, by: $ff} end),
   remedies: ($rem | lines)}
  # 2.x can leave out whole packages by a filter file and gives no number.
  + (if $major == "2" and $ff != "" then {filter_files: $ff} else {} end)' > "$SCAN_TMP/scan.json"
scanner_record "$rc" "$detail" "$SCAN_TMP/scan.json"

fragment="$(scanner_jq -nc \
  --arg name "osv-scanner" \
  --arg status "$status" \
  --argjson findings "$findings" \
  --arg raw "$raw" \
  --arg err "$detail" \
  --argjson raw_known "$([ "$nothing_inside" = "true" ] && echo false || echo true)" \
  '{name: $name, status: $status, findings: $findings}
   + (if $raw_known then {raw: $raw} else {} end)
   + (if $err == "" then {} else {error_detail: $err} end)')"

if [ -n "$OUTPUT" ]; then
  printf '%s\n' "$fragment" > "$OUTPUT"
else
  printf '%s\n' "$fragment"
fi

exit "$exit_rc"
