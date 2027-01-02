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
# 2.x leaves a report also when the call analysis failed; it is tried again too.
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
# A file counts as scanned only when the report shows every package that the
# file holds. Packages that are not in the report are scanned once more from a
# list of their own; what is missing after that is an error. The packages of a
# requirements.txt and a pom.xml are not counted, and the record says so; what
# 2.x passes over in them is named. An entry that the count does not recognise is
# an error too.
#
# 2.x passes over a package that it cannot look up, and over a part of a file
# that it cannot read, with no more than a message. Such a run is an error. The
# error output is used for this too: it can stop a run, but never pass one. Only
# a package that a filter file beside the lock file took out is no error.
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
# shellcheck source=SCRIPTDIR/../../lib/lock-file-packages.sh
. "$(dirname "$_check_lib")/lock-file-packages.sh" || { echo "run.sh: lock-file-packages.sh not found" >&2; exit 1; }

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
_tab="$(printf '\t')"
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

# _dead_links <dir>: the links in the folder that have the name of a known lock
# file and lead to no file.
_dead_links() {
  local pattern f
  while read -r pattern _; do
    [ -n "$pattern" ] || continue
    # shellcheck disable=SC2231  # the pattern may hold a *
    for f in "$1"/$pattern; do
      if [ -L "$f" ] && [ ! -f "$f" ]; then
        f="${f#./}"; printf '%s\n' "${f//$_nl/?}"
      fi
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
: > "$SCAN_TMP/dead"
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
    _dead_links "$d" >> "$SCAN_TMP/dead"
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

sort -u -o "$SCAN_TMP/dead" "$SCAN_TMP/dead"
if [ "${#FOUND_DIRS[@]}" -eq 0 ] && [ -s "$SCAN_TMP/dead" ]; then
  # A lock file is meant to be here, so "no lock file" would be wrong.
  detail="$(jq -Rrs '"lock files not scanned: " + (split("\n") | map(select(. != "") | gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; "?"))
    | (.[:10] | join(", ")) + (if length > 10 then " and \(length - 10) more" else "" end))
    + ": a link that leads to no file"' "$SCAN_TMP/dead")"
  echo "run.sh: osv-scanner: $detail" >&2
  jq -Rs '(split("\n") | map(select(. != ""))) as $links
    | {call_analysis: "default", first_failure: null, lockfiles_expected: $links, lockfiles_scanned: [],
       lockfiles_without_packages: [], lockfiles_not_supported: [], lockfiles_scanned_twice: [],
       lockfiles_incomplete: [], lockfiles_not_counted: [], packages_without_version: [], filtered: null,
       remedies: ($links | map(. + ": this link leads to no file. Put the real lock file there and commit it, or take the link away"))}' \
    "$SCAN_TMP/dead" > "$SCAN_TMP/scan.json"
  scanner_record null "$detail" "$SCAN_TMP/scan.json"
  fragment="$(jq -nc --arg err "$detail" '{name: "osv-scanner", status: "errored", findings: [], error_detail: $err}')"
  if [ -n "$OUTPUT" ]; then printf '%s\n' "$fragment" > "$OUTPUT"; else printf '%s\n' "$fragment"; fi
  exit 1
fi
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
  while IFS= read -r lf; do
    [ -n "$lf" ] || continue
    # <how> <kind> <way out> <file name>; a name may begin with a blank.
    how="${lf%% *}"; lf="${lf#* }"
    kind="${lf%% *}"; lf="${lf#* }"
    way="${lf%% *}"; lf="${lf#* }"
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
# The lists of packages that are scanned once more, and where the scanner sees
# them. In container mode the folder is there only when a list exists.
_more="$(cd "$SCAN_TMP" && pwd -P)/more"
_more_seen="$_more"
[ "$RUNTIME_PROFILE" != "container" ] || _more_seen="/gaia-more"
_mounts=()

# _osv <arguments>: one scan of osv-scanner, on this computer or in the
# container. With --version alone it only asks for the version.
_osv() {
  [ "$*" = --version ] || set -- scan --format json "${_options[@]}" "$@"
  if [ "$RUNTIME_PROFILE" = "container" ]; then
    ${_limit[@]+"${_limit[@]}"} docker run --rm --network=none \
      -v "${_cwd}:/workspace:ro" ${_mounts[@]+"${_mounts[@]}"} \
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

# _odd_messages <error output>: the lines of 2.x that say that something was
# left out, not read or not understood. A line with such a word that is not
# known to be harmless counts, so that a new message of this kind is noticed.
# Packages that were not looked up are counted in _skipped_packages.
# Harmless are also: two messages about a line number only; a .NET package
# without a fixed version, which the report shows; a .NET entry without a name,
# which _nameless names; and half of a long key in a yarn.lock, whose packages
# the count compares.
_no_name='^Skipping package with missing or unresolved name ".*" in ".*"$'
_odd_messages() {
  grep -iE "skip|ignor|filter|exclud|support|scannable|cannot|can't|could not|unable|fail|error|invalid|missing|malformed|unresolved|ambiguous|non-concrete|not found|no such|openAndExtract" "$1" \
    | grep -vE -e '^Scanning dir |^Scanned .* and found [0-9]+ packages?$' \
      -e '^Starting filesystem walk |^End status: |^Status: new inodes: ' \
      -e '^Loaded filter from: |^Filtered [0-9]+ vulnerabilit(y|ies) from output$' \
      -e '^Filtered [0-9]+ (local/unscannable|ignored) package/s from the scan\.$' \
      -e '^Package .* has been filtered out because: ' \
      -e '^[^ ]+ (has|and [0-9]+ alias(es)? have) been filtered out because: ' \
      -e '^warning: .* has (multiple ignores for|at least one ignore entry using) ' \
      -e ' has unused (ignores|overrides):$|^ - ' \
      -e '^Skipping .*: short commit hash .* cannot be queried' \
      -e '^No package sources found|^Skipping call analysis on ' \
      -e '^Ambiguous interpolation match for |^Could not identify line number for package ' \
      -e '^Package ".*" has non-concrete version ".*" in ".*"; emitting empty version$' \
      -e "$_no_name" \
      -e '^Failed to determine version of \? .* while parsing a yarn\.lock$' \
      -e '^Error running vulnmatch/|^error when retrieving vulns: |^Error during extraction: \(extracting as vulnmatch/' || true
}

# The package address of a folder in place of a module, or of a linked package.
_own_purl='[?&](replace_path=|source=LOCAL(&|$))'

# _broke_off <error output>: 2.x keeps the findings it has when the lookup breaks
# off, and then ends with exit 1 as after a full one. Only the error output tells
# it; the second text is the one before 2.5.0, the third the one up to 2.7.0. Text
# of the project that looks like this line can stop a review, but never pass one.
_broke_off() {
  [ "$_major" = 2 ] && grep -qE '^(Error running vulnmatch/|error when retrieving vulns: |Error during extraction: \(extracting as vulnmatch/)' "$1"
}

# _skipped_packages: what 2.x did not look up, from its report. Writes the file
# "skipped": {own, missed, stops, whys, counted}. "missed" are all packages that
# were not looked up; "stops" are those that make the run incomplete, all but the
# packages without a fixed version, which are only named. A package without a
# name cannot be named, so it stops. Those of an SBOM never stop: it is no lock
# file, and 1.x passes over them too. "own" are packages of the project
# itself (a folder that go.mod puts in place of a module, a linked npm package):
# there is nothing to look up. "counted" are all that 2.x counts
# in its message, so that one that is not in the report is noticed. Of a long key
# in a yarn.lock ("? " in front) 2.x makes two entries, one without a version and
# one without a name; they are counted and nothing else, because the packages of
# that file are compared.
_skipped_packages() {
  jq -c --arg root "$_root" --arg cwd "$_cwd/" --arg phys "$(pwd -P)/" --arg own_purl "$_own_purl" '
    def plain: gsub("[\\p{Cc}\\p{Cf}\\p{Zl}\\p{Zp}]"; "?");
    def short: plain | if length > 80 then .[:77] + "..." else . end;
    def text(f): (f // "") | tostring;
    [.results[] | (.source.path | ltrimstr($root) | ltrimstr($cwd) | ltrimstr($phys) | ltrimstr("./") | plain) as $file
     | (.source.type == "sbom") as $sbom
     | .packages[].package
     | text(.version) as $v | text(.commit) as $c | text(.purl) as $purl
     | ($purl | test("[?&]replace_path=")) as $replaced
     | text(.name) as $name
     | (if $c != "" and ($c | length) < 40 then (if $file | test("(^|/)bun\\.lock$") then "bun" else "commit" end)
        elif ($name == "unknown" and (text(.ecosystem) | startswith("Maven"))) or ($c == "" and $name == "") then "name"
        elif $c == "" and $v == "" then "version"
        elif $c == "" and .ecosystem == "" then "kind"
        else "" end) as $found
     | (if ($file | test("(^|/)yarn\\.lock$")) and ($name == "" or ($name | startswith("? "))) then "" else $found end) as $why
     | ($purl | test($own_purl)) as $own
     | {own: $own, why: $why, sbom: $sbom, counted: ($replaced or $found != ""),
        text: ((text(.name) | if . == "" then "?" else short end) + (if $v == "" then "" else " " + ($v | short) end) + " in " + $file
          + (if $own then ""
             elif $why == "commit" or $why == "bun" then " (its commit \($c | short) is cut short)"
             elif $why == "version" then " (no fixed version)"
             elif $why == "kind" then " (osv.dev has no such kind of package)"
             elif $why == "name" then " (no name)" else "" end))}]
    | def stopping: select((.own | not) and (.sbom | not) and .why != "" and .why != "version");
      {own: [.[] | select(.own) | .text] | unique,
       missed: [.[] | select((.own | not) and .why != "") | .text] | unique,
       stops: [.[] | stopping | .text] | unique,
       whys: [.[] | stopping | .why] | unique,
       counted: [.[] | select(.counted)] | length}' "$SCAN_TMP/report" > "$SCAN_TMP/skipped" 2>/dev/null
}

# _nameless: entries of a .NET project file that 2.x passed over because they have
# no name of their own. One with a variable as its name goes to the list "passed",
# like the packages that were not looked up. One without Include changes or removes
# a package of another place; its file goes to the list "parts".
_nameless() {
  local line name file
  { grep -E "$_no_name" "$SCAN_TMP/err" || true; } | sort -u | while IFS= read -r line; do
    file="${line##*\" in \"}"; name="${line%\" in \"*}"
    file="$(printf '/%s\n' "${file%\"}" | _relative)"; name="${name#*unresolved name \"}"
    if [ -n "$name" ]; then
      printf '%s in %s (its name is a variable)\n' "$name" "$file" >> "$SCAN_TMP/passed"
    else
      printf '%s: an entry without Include was passed over, such as a PackageReference with Update; a version in it was not looked up\n' "$file"
    fi
  done | sort -u >> "$SCAN_TMP/parts"
}

# _passed_over: what 2.x passed over in a pom.xml or a requirements.txt, for the
# file that _count_packages is at. Uses n, format and path. The names go to the
# list "passed"; from parts of a pom.xml that other files use only the number.
_passed_over() {
  [ "$_major" = 2 ] && [ -r "$path" ] || return 0
  local folder=./ taken=/dev/null
  case "$path" in */*) folder="${path%/*}/" ;; esac
  [ ! -f "${folder}osv-scanner.toml" ] || taken="$SCAN_TMP/out"
  [ -f "$SCAN_TMP/count/$n.shown" ] || : > "$SCAN_TMP/count/$n.shown"
  lock_file_declared "$format" "$path" > "$SCAN_TMP/declared"
  lock_file_passed_over "$format" "$SCAN_TMP/declared" "$SCAN_TMP/count/$n.shown" \
    | _path="$path" _parts="$SCAN_TMP/parts" _taken="$SCAN_TMP/taken" awk -F '\t' '
      !second { out[tolower($1)] = $1 " " $2; next }
      $1 == "D" && (tolower($2) in out) { print out[tolower($2)] " in " ENVIRON["_path"] >> ENVIRON["_taken"]; next }
      $1 == "D" { name = $2; gsub(/[^A-Za-z0-9@\/._:+~${}-]/, "?", name); print substr(name, 1, 80) " in " ENVIRON["_path"] " (osv-scanner did not read this entry)" }
      $1 == "A" { lines++ }
      $1 == "O" { parts++ }
      END {
        if (lines) print lines " without a name in " ENVIRON["_path"] " (an address or a folder)"
        if (parts) print ENVIRON["_path"] ": not looked up for this file: " parts " below dependencyManagement, profiles or plugins" >> ENVIRON["_parts"]
      }' "$taken" second=1 - >> "$SCAN_TMP/passed"
}

# _link_in <path>: the first part of the path that is a link, or nothing.
_link_in() {
  local rest="$1" p=""
  while [ -n "$rest" ]; do
    p="$p${rest%%/*}"
    if [ -L "$p" ]; then printf '%s\n' "$p"; return 0; fi
    case "$rest" in */*) rest="${rest#*/}"; p="$p/" ;; *) rest="" ;; esac
  done
}

# _ignored_above <path>: the .gitignore file in a folder above the repository
# that covers the path, or nothing. git does not use such a file; 2.x does.
_ignored_above() {
  local full top above
  full="$(pwd -P)/$1"
  top="$(git rev-parse --show-toplevel 2>/dev/null)" || top=""
  top="${top:-$(pwd -P)}"
  [ -d "$SCAN_TMP/git" ] || git init -q --bare --template= "$SCAN_TMP/git" >/dev/null 2>&1 || return 0
  above="${top%/*}"
  while [ -n "$above" ]; do
    if [ -f "$above/.gitignore" ] && (cd "$above" && GIT_DIR="$SCAN_TMP/git" GIT_WORK_TREE="$above" \
      git -c core.bare=false -c core.excludesFile=/dev/null check-ignore -q --no-index -- "${full#"$above"/}") 2>/dev/null; then
      printf '%s\n' "$above/.gitignore"
      return 0
    fi
    above="${above%/*}"
  done
}

# _scan_single: scan each file of the list "missing" alone. Those with exit 128
# hold no package; their names go to the list "empty". So do those with exit 0
# whose packages are counted: osv-scanner leaves out the packages that the
# project itself holds, and then the file is not in its report. When the count
# finds other packages in one, they are missing like those of any other file. All
# these scans share the time limit of the adapter, less a part for writing the
# result.
_scan_single() {
  local line path left before one_rc target
  while IFS= read -r line; do
    path="${line#* }"
    grep -qxF -- "$path" "$SCAN_TMP/missing" || continue
    _time_left || return 0
    one_rc=0
    target="$_root$path"
    case "$path" in
      *,*)
        # osv-scanner takes a comma for the end of a path: scan a copy.
        mkdir -p "$_more/one" && cp -- "$path" "$_more/one/file" && chmod -R a+rX "$_more" || continue
        target="$_more_seen/one/file"
        [ -z "$_root" ] || _mounts=(-v "$_more:$_more_seen:ro") ;;
    esac
    before="$SECONDS"
    _osv --lockfile "${line%% *}:$target" > /dev/null 2> "$SCAN_TMP/single.err" < /dev/null || one_rc=$?
    # Without a timeout command the clock tells it.
    [ "$SECONDS" -le "$((left + before))" ] || one_rc=124
    # "No packages" does not count when 2.x says that it could not read a part.
    if [ "$_major" = 2 ] && [ -n "$(_odd_messages "$SCAN_TMP/single.err")" ]; then
      _odd_messages "$SCAN_TMP/single.err" >> "$SCAN_TMP/odd"
      continue
    fi
    # A link to a file of the project that was passed over: read alone it has
    # findings. The count has its packages looked up for the report.
    if [ "$one_rc" -eq 1 ] && [ -n "$(_link_in "$path")" ]; then
      case "$(_real_path "$path")" in "$(pwd -P)"/*) one_rc=0 ;; esac
    fi
    case "$one_rc" in
      128) printf '%s\n' "$path" >> "$SCAN_TMP/empty" ;;
      0)
        # A go.mod with something passed over, of which the count finds nothing.
        if lock_file_packages "${line%% *}" "$path" > "$SCAN_TMP/single" && { [ "${line%% *}" != go.mod ] \
          || [ -s "$SCAN_TMP/single" ] || ! grep -q '^Filtered ' "$SCAN_TMP/single.err"; }; then
          printf '%s\n' "$path" >> "$SCAN_TMP/empty"
        fi ;;
      124) _out_of_time=true ;;
    esac
  done < "$_formats"
}

# _time_left: seconds for a further scan, less a part for writing the result.
# Sets _limit; 1 when the time is up.
_time_left() {
  local bin
  left=$((10#$TIMEOUT - 10#$TIMEOUT / 20 - 1 - SECONDS))
  if [ "$left" -le 0 ]; then _out_of_time=true; return 1; fi
  bin="$(command -v timeout || command -v gtimeout)" || bin=""
  [ -z "$bin" ] || _limit=("$bin" "$left")
}

# _lock_sources <jq code>: run it for each lock file in the report, with $path as
# the file list has it. Folders, such as the repository itself, are left out.
_lock_sources() {
  local code="$1"; shift
  [ "$SCANNER_NO_REPORT" = "false" ] || return 0
  jq -r --arg root "$_root" --arg cwd "$_cwd/" --arg phys "$(pwd -P)/" "$@" '
    def clean: tostring | gsub("[\\x00-\\x1f]"; "?");
    .results[] | select((.source.type // "lockfile") == "lockfile")
    | (.source.path | ltrimstr($root) | ltrimstr($cwd) | ltrimstr($phys) | ltrimstr("./")) as $path
    | '"$code" "$SCAN_TMP/report"
}

# _taken_out: with PackageOverrides in a filter file 2.x leaves packages out of
# the report, and says so for each. They are named and not missing. That counts
# only with a filter file beside the lock file, and only when the report shows
# another package of it. Uses n and path; changes count/N.missing.
_taken_out() {
  local folder=./
  case "$path" in */*) folder="${path%/*}/" ;; esac
  [ "$_major" = 2 ] && [ -f "${folder}osv-scanner.toml" ] \
    && [ -s "$SCAN_TMP/count/$n.missing" ] && [ -s "$SCAN_TMP/count/$n.shown" ] || return 0
  cut -f 1-3 < "$SCAN_TMP/count/$n.missing" > "$SCAN_TMP/out.missing"
  lock_file_missing "$format" "$SCAN_TMP/out.missing" "$SCAN_TMP/out" > "$SCAN_TMP/out.left"
  : > "$SCAN_TMP/left"
  _path="$path" _left="$SCAN_TMP/left" awk -F '\t' '
    !second { still[$0]; next }
    !(($1 "\t" $2 "\t" $3) in still) && !(($1 "\t" $2) in still) { print $2 " " $3 " in " ENVIRON["_path"]; next }
    { print > ENVIRON["_left"] }' "$SCAN_TMP/out.left" second=1 "$SCAN_TMP/count/$n.missing" >> "$SCAN_TMP/taken"
  cp "$SCAN_TMP/left" "$SCAN_TMP/count/$n.missing"
}

# _format <path>: the format it was scanned as; a file further down has one by its
# name.
_format() {
  local found
  found="$(_path="$1" awk '{ i = index($0, " ") } substr($0, i + 1) == ENVIRON["_path"] { print substr($0, 1, i - 1); exit }' < "$_formats")"
  printf '%s\n' "${found:-${1##*/}}"
}

# _count_packages: compare each scanned file with the report. Writes
#   short        <number> <format> <path> of every file with packages that are
#                not in it
#   not_counted  files whose packages are not counted
#   no_version   <path>: <packages from a folder, an address or a repository, or
#                without a version>
#   taken        packages that a filter file took out of the report
# and for each number N the lists count/N (packages) and count/N.missing.
_count_packages() {
  local n=0 path format crc
  rm -rf "${SCAN_TMP:?}/count"
  mkdir "$SCAN_TMP/count"
  : > "$SCAN_TMP/short"; : > "$SCAN_TMP/no_version"; : > "$SCAN_TMP/taken"
  : > "$SCAN_TMP/passed"; : > "$SCAN_TMP/parts"
  # Packages that a filter file took out, <name> <version> as in the report.
  sed -n 's/^Package [^/]*\/\(.*\)\/\([^/]*\) has been filtered out because: .*$/\1'"$_tab"'\2/p' "$SCAN_TMP/err" "$SCAN_TMP/more.err" > "$SCAN_TMP/out"
  # A path with a line break would read as two.
  _lock_sources 'select($path | contains("\n")) | $path | clean' | sort -u - "$SCAN_TMP/breaks" > "$SCAN_TMP/not_counted"
  _lock_sources 'select($path | contains("\n") | not) | $path' | sort -u - "$SCAN_TMP/empty" "$SCAN_TMP/deeper" > "$SCAN_TMP/counted"
  # What the report shows, for each file apart: another file with the same
  # package says nothing.
  jq -Rn '[inputs] | to_entries | map({key: .value, value: (.key + 1)}) | from_entries' < "$SCAN_TMP/counted" > "$SCAN_TMP/numbers"
  # shellcheck disable=SC2016  # jq code
  _lock_sources '($number[0][$path] // empty) as $n | .packages[].package
    | "\($n)\t\(.name | clean)\t\(.version // "" | clean)"' \
    --slurpfile number "$SCAN_TMP/numbers" \
    | _dir="$SCAN_TMP/count" awk -F '\t' '
      $1 != last { if (last != "") close(file); last = $1; file = ENVIRON["_dir"] "/" $1 ".shown" }
      { print $2 "\t" $3 >> file }'
  # A package without a version and one of the project itself that 2.x shows are
  # named by _skipped_packages, and not here again.
  # shellcheck disable=SC2016  # jq code
  [ "$_major" != 2 ] || _lock_sources '($number[0][$path] // empty) as $n | .packages[].package
    | select(((.version // "") == "" and (.commit // "") == "") or (.purl // "" | tostring | test($own_purl)))
    | "\($n)\t\(.name | clean)"' \
    --arg own_purl "$_own_purl" --slurpfile number "$SCAN_TMP/numbers" \
    | _dir="$SCAN_TMP/count" awk -F '\t' '{ file = ENVIRON["_dir"] "/" $1 ".named"; print $2 >> file; close(file) }'
  while IFS= read -r path; do
    n=$((n + 1))
    format="$(_format "$path")"
    case "$format" in buildscript-gradle.lockfile) format=gradle.lockfile ;; esac
    crc=0
    lock_file_packages "$format" "$path" > "$SCAN_TMP/count/$n" || crc=$?
    if [ "$crc" -eq 2 ]; then printf '%s\n' "$path" >> "$SCAN_TMP/not_counted"; _passed_over; continue; fi
    [ "$crc" -eq 0 ] || printf 'U\t\tthe file cannot be read\n' >> "$SCAN_TMP/count/$n"
    [ -f "$SCAN_TMP/count/$n.shown" ] || : > "$SCAN_TMP/count/$n.shown"
    lock_file_missing "$format" "$SCAN_TMP/count/$n" "$SCAN_TMP/count/$n.shown" > "$SCAN_TMP/count/$n.missing"
    _taken_out
    [ ! -s "$SCAN_TMP/count/$n.missing" ] || printf '%s %s %s\n' "$n" "$format" "$path" >> "$SCAN_TMP/short"
    [ -f "$SCAN_TMP/count/$n.named" ] || : > "$SCAN_TMP/count/$n.named"
    # Names come from the project: ordinary characters, no blanks, not too many.
    _path="$path" awk -F '\t' '
      !second { named[$0]; next }
      $2 in named { next }
      $1 == "L" && !seen[$2]++ {
        name = $2; gsub(/[^A-Za-z0-9@\/._:+~-]/, "?", name)
        if (++n <= 10) text = text (n > 1 ? ", " : "") substr(name, 1, 80) ($3 == "" ? "" : " (" $3 ")")
      }
      END { if (n) print ENVIRON["_path"] ": " text (n > 10 ? ", ... (" n " in all)" : "") }' \
      "$SCAN_TMP/count/$n.named" second=1 "$SCAN_TMP/count/$n" >> "$SCAN_TMP/no_version"
  done < "$SCAN_TMP/counted"
  [ "$_major" != 2 ] || _nameless
}

# _deeper: lock files below the scanned folders that osv-scanner finds by name.
# When it shows no package of one, the file is not in the report; the count
# tells whether it holds any. Files that a .gitignore rule covers are left out,
# as osv-scanner does. _find_deeper gives them each with a 0 byte behind it, for
# the scanned folders or for a repository inside them; of such a one git itself
# lists only the folder.
# osv-scanner 2 does not follow a link in a scan of a folder. One to a file of the
# project is counted, so that its packages are looked up; any other goes to the
# list "links" and is not read. 1.x reads every link that leads to a file, also out
# of the project, so there such a file is counted like any other. A path with a line break would read as two; it
# goes to the list "breaks".
_find_deeper() (
  dirs=(.)
  if [ -n "$1" ]; then cd "$1" || exit 1; else dirs=("${SCAN_DIRS[@]}"); fi
  if git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    git --literal-pathspecs ls-files -z -c -o --exclude-standard -- "${dirs[@]}"
  else
    # A name such as -v or ! is no option of find.
    for i in "${!dirs[@]}"; do
      case "${dirs[$i]}" in .|/*) ;; *) dirs[i]="./${dirs[$i]}" ;; esac
    done
    find "${dirs[@]}" -name .git -prune -o \( -type f -o -type l \) -print0
  fi
)
# _real_path <file>: where a link ends, or nothing.
_real_path() {
  local p="$1" to i=0
  case "$p" in /*) ;; *) p="./$p" ;; esac
  while [ -L "$p" ]; do
    i=$((i + 1)); [ "$i" -le 20 ] || return 0
    to="$(readlink "$p")" || return 0
    case "$to" in /*) p="$to" ;; *) p="$(dirname "$p")/$to" ;; esac
  done
  to="$(cd "$(dirname "$p")" 2>/dev/null && pwd -P)" || return 0
  printf '%s/%s\n' "${to%/}" "${p##*/}"
}
_deeper() {
  local names="$_nl" name how f at="${1:-}"
  while read -r name _ how _; do
    [ "$how" != "read" ] || names="$names$name$_nl"
  done <<< "$_lock_table"
  while IFS= read -r -d '' f; do
    f="$at${f#./}"
    if [ -d "$f" ] && [ ! -L "$f" ]; then
      [ ! -e "$f/.git" ] || _deeper "${f%/}/"
      continue
    fi
    case "$names" in *"$_nl${f##*/}$_nl"*) ;; *) continue ;; esac
    case "$f" in *"$_nl"*) printf '%s' "$f" | tr '\001-\037' '?' >> "$SCAN_TMP/breaks"; echo >> "$SCAN_TMP/breaks"; continue ;; esac
    if [ -L "$f" ]; then
      case "$(_real_path "$f")" in
        "$(pwd -P)"/*) [ -f "$f" ] || { printf '%s\n' "$f" >> "$SCAN_TMP/links"; continue; } ;;
        *) [ "$_major" != 2 ] && [ -f "$f" ] || { printf '%s\n' "$f" >> "$SCAN_TMP/links"; continue; } ;;
      esac
    fi
    [ -f "$f" ] || continue
    grep -qxF -- "$f" "$_expected" || printf '%s\n' "$f"
  done < <(_find_deeper "$at" 2>/dev/null)
}

# _split <line of the list "short">: sets n, format and path. Blanks at the ends
# of a path belong to it.
_split() {
  n="${1%% *}"; path="${1#* }"
  format="${path%% *}"; path="${path#* }"
}

# _scan_rest <no report yet: true or false>: scan the packages that are not in
# the report once more, and add the result to the report under the name of their
# own lock file.
_scan_rest() {
  local line n format path list left before args=() more_rc=0
  : > "$SCAN_TMP/places"
  while IFS= read -r line; do
    _split "$line"
    mkdir -p "$_more/$n"
    list="$(lock_file_supplement "$format" "$SCAN_TMP/count/$n.missing" "$_more/$n")" || list=""
    [ -n "$list" ] || continue
    args+=(--lockfile "${list%% *}:$_more_seen/$n/${list%% *}")
    # A filter file of the project counts for the lock files beside it.
    case "$path" in
      /*) path="${path%/*}/" ;;
      */*) path="./${path%/*}/" ;;
      *) path="./" ;;
    esac
    [ ! -f "${path}osv-scanner.toml" ] || cp "${path}osv-scanner.toml" "$_more/$n/osv-scanner.toml"
    printf '%s\n' "$n" >> "$SCAN_TMP/places"
  done < "$SCAN_TMP/short"
  [ "${#args[@]}" -gt 0 ] || return 0
  _time_left || return 0
  [ "$call_analysis" = "default" ] || args+=(--no-call-analysis=all)
  # The user in the container is another one.
  chmod -R a+rX "$_more"
  [ -z "$_root" ] || _mounts=(-v "$_more:$_more_seen:ro")
  before="$SECONDS"
  _osv "${args[@]}" > "$SCAN_TMP/more.report" 2> "$SCAN_TMP/more.err" < /dev/null || more_rc=$?
  # Without a timeout command the clock tells it.
  [ "$SECONDS" -le "$((left + before))" ] || more_rc=124
  [ "$more_rc" -ne 124 ] || _out_of_time=true
  if ! scanner_judge osv-scanner "$more_rc" "$SCAN_TMP/more.report"; then
    SCANNER_NO_REPORT="$1"
    more_problem="$(scanner_detail "the packages that were scanned once more: $SCANNER_PROBLEM" "$SCAN_TMP/more.err")"
    return 0
  fi
  if _broke_off "$SCAN_TMP/more.err"; then
    SCANNER_NO_REPORT="$1"
    more_problem="the packages that were scanned once more: exit $more_rc, the lookup of the packages broke off"
    return 0
  fi
  [ "$_major" != 2 ] || _odd_messages "$SCAN_TMP/more.err" >> "$SCAN_TMP/odd"
  [ "$1" = "false" ] || printf '{"results":[]}\n' > "$SCAN_TMP/report"
  jq -s --arg seen "$_more_seen/" --arg base "${_root:-$_cwd/}" --rawfile short "$SCAN_TMP/short" '
    ($short | split("\n") | map(select(. != "") | capture("^(?<n>[^ ]+) [^ ]+ (?<path>.*)$") | {key: .n, value: .path})
      | from_entries) as $paths
    | .[0].results += [.[1].results[]
        | (.source.path | ltrimstr($seen) | split("/")[0]) as $n
        | select($paths[$n]) | .source.path = $base + $paths[$n]]
    | .[0]' "$SCAN_TMP/report" "$SCAN_TMP/more.report" > "$SCAN_TMP/report.both"
  mv "$SCAN_TMP/report.both" "$SCAN_TMP/report"
  # Exit 1 says that there are findings, in one of the two reports.
  if [ "$rc" -ne 1 ]; then rc="$more_rc"; fi
  while IFS= read -r line; do
    _split "$line"
    grep -qxF -- "$n" "$SCAN_TMP/places" || continue
    printf '%s (%s)\n' "$path" "$(cat "$_more/$n"/*.list | wc -l | tr -d ' ')" >> "$SCAN_TMP/completed"
  done < "$SCAN_TMP/short"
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
again=false
if ! scanner_judge osv-scanner "$rc" "$SCAN_TMP/report"; then
  if [ "$SCANNER_NO_REPORT" = "true" ]; then
    [ "$rc" -eq 128 ] || again=true
  elif [ "$_major" = 2 ] && [ "$rc" -eq 127 ]; then
    # 2.x could not load the packages of a Go project, or something else failed.
    again=true
  fi
elif [ "$_major" = 2 ] && grep -q '^Failed to run code analysis ' "$SCAN_TMP/err"; then
  # The same with findings: then the exit code is 1 as after a good scan.
  again=true
  SCANNER_PROBLEM="exit $rc, the call analysis failed"
fi
if [ "$again" = "true" ]; then
  # Second try. The first failure is recorded even when this one works.
  first_rc="$rc"
  first_detail="$(scanner_detail "$SCANNER_PROBLEM" "$SCAN_TMP/err")"
  call_analysis="off"
  _scan --no-call-analysis=all
  scanner_judge osv-scanner "$rc" "$SCAN_TMP/report" || true
fi
problem="$SCANNER_PROBLEM"
if [ -z "$problem" ] && _broke_off "$SCAN_TMP/err"; then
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
: > "$SCAN_TMP/odd"
_odd_messages "$SCAN_TMP/err" > "$SCAN_TMP/odd"
_out_of_time=false
if [ "$SCANNER_NO_REPORT" = "false" ] || [ "$rc" -eq 128 ]; then
  _scan_single
  sort -u -o "$SCAN_TMP/empty" "$SCAN_TMP/empty"
  sort -u -o "$SCAN_TMP/scanned" "$SCAN_TMP/scanned" "$SCAN_TMP/empty"
fi

# Does the report show every package of the files?
: > "$SCAN_TMP/completed"
more_problem=""
: > "$SCAN_TMP/more.err"
: > "$SCAN_TMP/deeper"; : > "$SCAN_TMP/links"; : > "$SCAN_TMP/breaks"
[ "$SCANNER_NO_REPORT" = "true" ] && [ "$rc" -ne 128 ] || _deeper > "$SCAN_TMP/deeper"
_count_packages
cp "$SCAN_TMP/short" "$SCAN_TMP/first_short"
if [ -s "$SCAN_TMP/short" ] && { [ -z "$problem" ] || [ "$rc" -eq 128 ]; }; then
  _before="$SCANNER_NO_REPORT"
  _scan_rest "$_before"
  if [ -s "$SCAN_TMP/completed" ]; then
    SCANNER_NO_REPORT=false
    problem=""
    _count_packages
  fi
fi
# A file with packages that are still missing was not scanned.
sed 's/^[^ ]* [^ ]* //' "$SCAN_TMP/short" | sort -u > "$SCAN_TMP/short.paths"
comm -23 "$SCAN_TMP/scanned" "$SCAN_TMP/short.paths" > "$SCAN_TMP/left" && mv "$SCAN_TMP/left" "$SCAN_TMP/scanned"
# shellcheck disable=SC2016  # jq code
_lock_sources 'select(.packages | length > 0) | $path | clean' | sort -u | comm -23 "$SCAN_TMP/empty" - \
  | comm -23 - "$SCAN_TMP/short.paths" > "$SCAN_TMP/left" && mv "$SCAN_TMP/left" "$SCAN_TMP/empty"
# "0 packages" is said of a file that is not counted only when it names none.
while IFS= read -r path; do
  format="$(_format "$path")"
  case "$format" in
    pom.xml|requirements.txt) [ -z "$(lock_file_declared "$format" "$path" 2>/dev/null || echo '?')" ] || continue ;;
  esac
  printf '%s\n' "$path"
done < "$SCAN_TMP/empty" > "$SCAN_TMP/left" && mv "$SCAN_TMP/left" "$SCAN_TMP/empty"
comm -23 "$_expected" "$SCAN_TMP/scanned" > "$SCAN_TMP/missing"
# <path>: <n> of <all> packages are not in the report: <the first three>. Of a
# text from the file only ordinary characters are shown.
: > "$SCAN_TMP/incomplete"
while IFS= read -r _line; do
  _split "$_line"
  _path="$path" awk -F '\t' -v all="$(sort -u "$SCAN_TMP/count/$n" | grep -c '^[PU]')" '
    NR <= 3 {
      entry = ""
      for (i = 2; i <= NF; i++) {
        part = $i
        # The third field of an unclear entry is a reason in our own words.
        if ($1 != "U" || i < 3) gsub(/[^A-Za-z0-9@\/._:+~-]/, "?", part)
        if (part != "") entry = entry (entry == "" ? "" : " ") part
      }
      text = text (NR > 1 ? ", " : "") substr(entry, 1, 120)
    }
    END { printf "%s: %s of %s packages are not in the report: %s%s\n", ENVIRON["_path"], NR, all, text, (NR > 3 ? ", ..." : "") }' \
    < "$SCAN_TMP/count/$n.missing" >> "$SCAN_TMP/incomplete"
done < "$SCAN_TMP/short"
while IFS= read -r path; do
  grep -qxF -- "$path" "$_expected" || printf '%s: a link to a file that is missing or outside the project, not read\n' "$path"
done < <(sort -u "$SCAN_TMP/links" "$SCAN_TMP/dead") >> "$SCAN_TMP/incomplete"
cat "$SCAN_TMP/parts" >> "$SCAN_TMP/incomplete"

# Exit 128 leaves no report. When every file is known to hold no package, that
# is a finished scan.
nothing_inside=false
if [ "$rc" -eq 128 ] && [ "$SCANNER_NO_REPORT" = "true" ] && [ ! -s "$SCAN_TMP/missing" ]; then
  nothing_inside=true
  problem=""
fi

# Findings that a filter file of the project took out. The numbers come from the
# error output, so they are shown and nothing else.
_filtered() { sed -n 's/^Filtered \([0-9]\{1,9\}\) vulnerabilit[a-z]* from output$/\1/p' "$1" | sort -n | tail -n 1; }
filtered="$(_filtered "$SCAN_TMP/err")"
more_filtered="$(_filtered "$SCAN_TMP/more.err")"
filtered=$((10#${filtered:-0} + 10#${more_filtered:-0}))
{
  sed -n 's/^Loaded filter from: //p' "$SCAN_TMP/err"
  # The copies for the second scan, under the name of the file they come from.
  while IFS= read -r _line; do
    _split "$_line"
    grep -qF "Loaded filter from: $_more_seen/$n/" "$SCAN_TMP/more.err" || continue
    case "$path" in */*) printf '%s/osv-scanner.toml\n' "${path%/*}" ;; *) echo osv-scanner.toml ;; esac
  done < "$SCAN_TMP/first_short"
} | _relative | sort -u \
  | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 }' \
  | jq -Rrs --argjson max "$_SCANNER_ERROR_MAX" 'gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; " ") | .[-$max:]' > "$SCAN_TMP/filters"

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
  while IFS= read -r _path; do
    _path="$_path" awk 'index($0, ENVIRON["_path"] ": ") == 1' < "$SCAN_TMP/incomplete"
  done < "$SCAN_TMP/missing" > "$SCAN_TMP/stops"
  [ ! -s "$SCAN_TMP/stops" ] || problem="$problem; $(awk '{ printf "%s%s", (NR > 1 ? "; " : ""), $0 }' "$SCAN_TMP/stops")"
  [ -z "$more_problem" ] || problem="$problem; $more_problem"
  [ "$_out_of_time" = "false" ] || problem="$problem (the time limit of ${TIMEOUT}s was reached)"
  # No hidden characters from the name of a folder.
  problem="$(printf '%s' "$problem" | jq -Rrs 'gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; "?")')"
  while IFS= read -r _path; do
    _path="$_path" awk 'index($0, ENVIRON["_path"] ": ") == 1' < "$_ways" >> "$SCAN_TMP/remedy"
    if grep -qxF -- "$_path" "$SCAN_TMP/short.paths"; then
      printf '%s: osv-scanner did not look up all packages of this file. Write the file again with its own tool; when that does not help, check these packages in another way. %s\n' \
        "$_path" "review.scanner_first_enabled: false turns off every scanner for the project, not only this one" >> "$SCAN_TMP/remedy"
    fi
    # 2.x leaves out links, and knows .gitignore files above the repository.
    _link=""
    _above=""
    if [ "$_major" = 2 ]; then
      _link="$(_link_in "$_path")"
      _above="$(_ignored_above "$_path")"
    fi
    if [ -n "$_link" ]; then
      printf '%s: %s is a link, and osv-scanner 2 leaves links out. %s\n' \
        "$_path" "$([ "$_link" = "$_path" ] && echo "this file" || echo "$_link")" \
        "Put the real file there and commit it" >> "$SCAN_TMP/remedy"
    fi
    if [ -n "$_above" ]; then
      printf '%s: a rule in %s, above the repository, covers this file, and osv-scanner 2 leaves such files out. %s\n' \
        "$_path" "$_above" "Change that rule, or put the repository into another folder" >> "$SCAN_TMP/remedy"
    fi
    if git check-ignore -q --no-index -- "$_path" 2>/dev/null; then
      printf '%s: a .gitignore rule covers this file, and osv-scanner leaves such files out. %s\n' \
        "$_path" "Take it out of .gitignore and commit it" >> "$SCAN_TMP/remedy"
    fi
  done < "$SCAN_TMP/missing"
fi

# What 2.x left out without an error.
echo '{"own":[],"missed":[],"stops":[],"whys":[],"counted":0}' > "$SCAN_TMP/skipped"
if [ "$_major" = 2 ]; then
  _left_out=""
  if [ "$SCANNER_NO_REPORT" = "false" ]; then
    if _skipped_packages; then
      _left_out="$(jq -r '.stops | (.[:10] | join(", ")) + (if length > 10 then " and \(length - 10) more" else "" end)' "$SCAN_TMP/skipped")"
      # Before 2.3.0 the report does not name them; then only the number is known.
      _count="$(sed -n 's/^Filtered \([0-9]\{1,9\}\) local\/unscannable package\/s from the scan\.$/\1/p' "$SCAN_TMP/err" "$SCAN_TMP/more.err" \
        | awk '{ n += $1 } END { printf "%d", n }')"
      _count=$((_count - $(jq '.counted' "$SCAN_TMP/skipped")))
      if [ "$_count" -gt 0 ]; then
        _left_out="${_left_out:+$_left_out, }$_count that osv-scanner $_version does not name"
        echo "osv-scanner $_version left out packages without a name: install 2.8.1, which names them" >> "$SCAN_TMP/remedy"
      fi
    else
      echo '{"own":[],"missed":[],"stops":[],"whys":[],"counted":0}' > "$SCAN_TMP/skipped"
      problem="${problem:-exit $rc}, the packages in the report cannot be read"
    fi
  fi
  if [ -n "$_left_out" ]; then
    problem="${problem:-exit $rc}, packages not looked up: $_left_out"
    jq -r '.whys[] | if . == "version" then empty
      elif . == "bun" then "bun.lock holds only a short commit for a package from GitHub, so osv-scanner 2 cannot look it up: take the package from the registry"
      elif . == "kind" then "packages of a kind that osv.dev does not know are not looked up: check them in another way"
      elif . == "commit" then "packages with a commit that is cut short are not looked up: write all 40 characters of it into the lock file"
      else "packages without a name are not looked up: name them in the pom.xml" end' "$SCAN_TMP/skipped" >> "$SCAN_TMP/remedy"
  fi
  sort -u -o "$SCAN_TMP/odd" "$SCAN_TMP/odd"
  if [ -s "$SCAN_TMP/odd" ]; then
    problem="${problem:-exit $rc}, osv-scanner left something out or could not read it: $(cut -c1-300 "$SCAN_TMP/odd" \
      | awk 'NR <= 3 { printf "%s%s", (NR > 1 ? "; " : ""), $0 } END { if (NR > 3) printf " and %d more", NR - 3 }' \
      | jq -Rrs 'gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; "?")')"
    echo "osv-scanner names what it left out or could not read: repair that file or entry" >> "$SCAN_TMP/remedy"
  fi
fi

raw="$(cat "$SCAN_TMP/report")"

to_map="$raw"
[ "$SCANNER_NO_REPORT" = "false" ] || to_map=""

# Map osv-scanner JSON into findings[]. Each finding carries the
# affected package name so cross-source dedup can match on (package, id)
# rather than advisory id alone, and the version and the lock file, because one
# advisory can hit two versions and two folders. The lock file is no "path": that
# would leave the finding out when the story did not change its line.
findings="$(printf '%s' "$to_map" | jq -c --arg ca "$call_analysis" \
  --arg root "$_root" --arg cwd "$_cwd/" --arg phys "$(pwd -P)/" '
  [(.results // [])[]
   | ((.source.path // "") | ltrimstr($root) | ltrimstr($cwd) | ltrimstr($phys) | ltrimstr("./")) as $path
   | ($path | gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; "?")) as $file
   | (.packages // [])[] | . as $pkg |
   ($pkg.vulnerabilities // [])[] |
   {
     id: (.id // "unknown"),
     package: ($pkg.package.name // ""),
     version: ([$pkg.package.version, $pkg.package.commit | select(type == "string" and . != "")] | first // ""),
     lockfile: $path,
     severity: (if (.database_specific.severity // "MODERATE") == "CRITICAL" then "critical"
                elif (.database_specific.severity // "MODERATE") == "HIGH" then "high"
                elif (.database_specific.severity // "MODERATE") == "MODERATE" then "medium"
                else "low" end),
     message: ((.summary // .id // "vulnerability detected")
               + (if $ca == "off" then " [scanned without call analysis: may be in code that is never called]" else "" end)
               + (if $file == "" then "" else " in " + $file end)),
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
  --rawfile completed "$SCAN_TMP/completed" --rawfile incomplete "$SCAN_TMP/incomplete" \
  --rawfile uncounted "$SCAN_TMP/not_counted" --rawfile nover "$SCAN_TMP/no_version" \
  --rawfile passed "$SCAN_TMP/passed" --rawfile taken "$SCAN_TMP/taken" --arg major "$_major" --slurpfile skip "$SCAN_TMP/skipped" \
  --argjson fn "$filtered" --arg ff "$(cat "$SCAN_TMP/filters")" '
  def lines: split("\n") | map(select(length > 0));
  # Without hidden characters: a reviewer reads these.
  def plain: map(gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; "?"));
  {call_analysis: $ca,
   first_failure: (if $fd == "" then null else {exit_code: $frc, detail: $fd} end),
   lockfiles_expected: ($exp | lines),
   lockfiles_scanned: ($got | lines),
   lockfiles_without_packages: ($empty | lines),
   lockfiles_not_supported: ($un | lines),
   lockfiles_scanned_twice: ($completed | lines | plain),
   lockfiles_incomplete: ($incomplete | lines | plain),
   lockfiles_not_counted: ($uncounted | lines | plain),
   packages_without_version: ($nover | lines | plain),
   filtered: (if $fn == 0 then null else {count: $fn, by: $ff} end),
   remedies: ($rem | lines)}
  # 2.x can leave out whole packages by a filter file and gives no number.
  + (if $major == "2" and $ff != "" then {filter_files: $ff} else {} end)
  + (if $taken == "" then {} else {packages_taken_out: ($taken | lines | unique | plain)} end)
  + ($skip[0] | .missed = (.missed + ($passed | lines | plain) | unique) | (if .missed == [] then {} else {packages_not_looked_up: .missed} end)
    + (if .own == [] then {} else {packages_of_the_project: .own} end))' > "$SCAN_TMP/scan.json"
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
