#!/usr/bin/env bash
# scanner-evidence-status.sh — what the scanner evidence of a story proves.
# Read-only.
#
# Prints one line per story, fields separated by a tab:
#   <story key>  <state>  [<detail>]
#
# States:
#   scanned                        every scanner left a valid report
#   scanned without call analysis  the same, but osv-scanner needed a second
#                                  try that cannot tell whether vulnerable code
#                                  is ever called
#   ..., <N> packages not looked up
#                                  added to these two: osv-scanner passed over
#                                  packages without a fixed version; the detail
#                                  begins with their names
#   skipped: <reason>              no scanner had anything to scan
#   turned off                     scanner-first evidence is off in the config
#   failed scan                    a scanner is missing, crashed or left no
#                                  readable report, also when older evidence
#                                  calls that passed; or a result file is
#                                  damaged or was changed later
#   no evidence                    there is no evidence file
#
# Without --story it lists every story whose Security Review row is PASSED.
#
# The detail ends with the commit that was scanned, when it is recorded. It is
# not compared with the commit of the review.
#
# The newest round counts, unless --run-id names one. Limits: evidence that
# was written before the scanned lock files were recorded cannot show whether a
# folder was left out (the detail says so), and old owasp-dependency-check
# evidence holds no raw report to check.
#
# Usage:
#   scanner-evidence-status.sh [--story <key>] [--run-id <id>]
#
# Exit codes: 0 = printed, 1 = no story folder or unknown story, 2 = wrong use

set -euo pipefail
LC_ALL=C
export LC_ALL

ME="scanner-evidence-status.sh"
PLUGIN_SCRIPTS="$(cd "$(dirname "$0")/../.." && pwd)"
usage_error() { printf '%s: %s\n' "$ME" "$1" >&2; exit 2; }

TAB="$(printf '\t')"
STORY=""
RUN_ID=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --story|--run-id)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "$1 needs a value"
      if [ "$1" = "--story" ]; then STORY="$2"; else RUN_ID="$2"; fi
      shift 2 ;;
    -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) usage_error "unknown argument: $1" ;;
  esac
done
case "$RUN_ID" in */*|*..*) usage_error "invalid run id: $RUN_ID" ;; esac
command -v jq >/dev/null 2>&1 || { printf '%s: jq is needed\n' "$ME" >&2; exit 1; }

# shellcheck source=SCRIPTDIR/../../lib/gaia-paths.sh
. "$PLUGIN_SCRIPTS/lib/gaia-paths.sh"
# shellcheck source=SCRIPTDIR/../../lib/scanner-report-check.sh
. "$PLUGIN_SCRIPTS/lib/scanner-report-check.sh"

IMPL="${IMPLEMENTATION_ARTIFACTS:-$GAIA_ARTIFACTS_DIR/implementation-artifacts}"
[ -d "$IMPL" ] || { printf '%s: no story folder: %s\n' "$ME" "$IMPL" >&2; exit 1; }

# _other_story <manifest> <key>: the manifest names another story.
_other_story() { jq -e --arg k "$2" '(.story // $k) != $k' "$1" >/dev/null 2>&1; }

# _newest_manifest <story folder> <key>: path of the manifest that counts, or
# nothing. Rounds are ordered by the time in their name; when one has none, by
# the time of the file. Older layouts keep several stories in one folder, so
# evidence that names another story never counts.
_newest_manifest() {
  local dir="$1" key="$2" m run stamp all_stamped=true stamped=""
  local found=()
  if [ -n "$RUN_ID" ]; then
    m="$dir/scanner-evidence/$RUN_ID/evidence-manifest.json"
    if [ -f "$m" ] && ! _other_story "$m" "$key"; then printf '%s\n' "$m"; fi
    return 0
  fi
  for m in "$dir"/scanner-evidence/*/evidence-manifest.json; do
    [ -f "$m" ] || continue
    ! _other_story "$m" "$key" || continue
    found+=("$m")
    run="${m%/evidence-manifest.json}"
    run="${run##*/}"
    stamp="$(printf '%s' "$run" | sed -n 's/.*\([0-9]\{8\}T[0-9]\{6\}Z\).*/\1/p')"
    [ -n "$stamp" ] || all_stamped=false
    stamped="$stamped$stamp $m
"
  done
  [ "${#found[@]}" -gt 0 ] || return 0
  if [ "$all_stamped" = "true" ]; then
    printf '%s' "$stamped" | sort | tail -n 1 | sed 's/^[^ ]* //'
  else
    # shellcheck disable=SC2012  # order by file time; one path per line
    ls -t "${found[@]}" | sed -n 1p
  fi
}

# _judge <manifest>: print "<state>" or "<state><tab><detail>".
_judge() {
  local m="$1" dir count i a name state frag text failed="" skipped="" notes="" scanned=false no_calls=false missed=0
  dir="${m%/*}"
  if ! jq -e 'type == "object"' "$m" >/dev/null 2>&1; then
    printf 'failed scan\tthe evidence manifest is not readable\n'
    return 0
  fi
  if jq -e '.enabled == false' "$m" >/dev/null; then
    printf 'turned off\n'
    return 0
  fi
  count="$(jq '.adapters // [] | length' "$m")"
  i=0
  while [ "$i" -lt "$count" ]; do
    a="$(jq -c --argjson i "$i" '.adapters[$i]' "$m")"
    i=$((i + 1))
    name="$(printf '%s' "$a" | jq -r '.name // "?"')"
    state="$(printf '%s' "$a" | jq -r '.state // "?"')"
    case "$state" in
      available)
        frag="$(printf '%s' "$a" | jq -r '.fragment // ""')"
        if [ -z "$frag" ] || [ ! -f "$dir/$frag" ]; then
          failed="${failed:+$failed; }$name: the result file is missing"
        elif text="$(printf '%s' "$a" | jq -r '.sha256 // ""')"; [ -n "$text" ] && [ "$text" != "$(scanner_file_sha256 "$dir/$frag")" ]; then
          failed="${failed:+$failed; }$name: the result file was changed later (its checksum differs)"
        elif ! scanner_fragment_proven "$name" "$dir/$frag"; then
          failed="${failed:+$failed; }$name: recorded as passed, but the result file is damaged or of another scanner, or the raw report in it is empty or not readable"
        else
          scanned=true
          if printf '%s' "$a" | jq -e '.scan.call_analysis? == "off"' >/dev/null; then no_calls=true; fi
          missed=$((missed + $(printf '%s' "$a" | jq '.scan.packages_not_looked_up? // [] | length')))
          text="$(printf '%s' "$a" | scanner_scan_notes | tr '\t\n' '  ' | sed 's/ $//')"
          [ -z "$text" ] || notes="${notes:+$notes; }$name: $text"
        fi ;;
      not_applicable)
        text="$(printf '%s' "$a" | jq -r '.skip_reason // "nothing to scan"' | tr '\t\n' '  ' | sed 's/ $//')"
        skipped="${skipped:+$skipped; }$name skipped: $text" ;;
      *)
        text="$(printf '%s' "$a" | jq -r '.error.detail? // .failure_kind // .state // "unknown"' | tr '\t\n' '  ' | sed 's/ $//')"
        failed="${failed:+$failed; }$name: $text" ;;
    esac
  done
  if [ -z "$failed" ] && ! jq -e '.complete == true' "$m" >/dev/null; then
    failed="$(jq -r '.error.detail? // "the evidence is incomplete"' "$m" | tr '\t\n' '  ' | sed 's/ $//')"
  fi
  case "$missed" in
    0) missed="" ;;
    1) missed=", 1 package not looked up" ;;
    *) missed=", $missed packages not looked up" ;;
  esac
  if [ -n "$failed" ]; then
    printf 'failed scan\t%s\n' "$failed"
  elif [ "$no_calls" = "true" ]; then
    printf 'scanned without call analysis%s\t%s\n' "$missed" "$notes${skipped:+; $skipped}"
  elif [ "$scanned" = "true" ]; then
    text="$notes${notes:+${skipped:+; }}$skipped"
    printf 'scanned%s%s\n' "$missed" "${text:+$(printf '\t')$text}"
  elif [ -n "$skipped" ]; then
    # Without the scanner's name when only one reason exists.
    text="$(jq -r '[.adapters[] | .skip_reason // "nothing to scan"] | unique | join("; ")' "$m" | tr '\t\n' '  ' | sed 's/ $//')"
    printf 'skipped: %s\t%s\n' "$text" "$skipped"
  else
    printf 'failed scan\tno scanner is recorded\n'
  fi
}

# _line <key> <story file>
_line() {
  local m text sha
  m="$(_newest_manifest "$(dirname "$2")" "$1")"
  if [ -z "$m" ]; then
    printf '%s\tno evidence\n' "$1"
  else
    text="$(_judge "$m")"
    sha="$(jq -r '.head_sha // "" | .[0:12]' "$m" 2>/dev/null)" || sha=""
    if [ -n "$sha" ]; then
      case "$text" in *"$TAB"*) text="$text; commit $sha" ;; *) text="$text${TAB}commit $sha" ;; esac
    fi
    printf '%s\t%s\n' "$1" "$text"
  fi
}

if [ -n "$STORY" ]; then
  file="$("$PLUGIN_SCRIPTS/resolve-story-file.sh" "$STORY" 2>/dev/null)" || file=""
  [ -n "$file" ] && [ -f "$file" ] || { printf '%s: story not found: %s\n' "$ME" "$STORY" >&2; exit 1; }
  _line "$STORY" "$file"
  exit 0
fi

{ grep -rlE '^\| *Security Review *\| *(- *)?(\[[xX]\] *)?PASSED *\|' "$IMPL" --include='*.md' 2>/dev/null || true; } | sort \
  | while IFS= read -r file; do
      # The story key from the frontmatter; other files with such a table
      # (summaries, reports) have none.
      key="$(awk '{ sub(/\r$/, "") } NR == 1 && $0 != "---" { exit } NR > 1 && $0 == "---" { exit } /^key:/ { sub(/^key:[ \t]*/, ""); gsub(/["\047 \r]/, ""); print; exit }' "$file")"
      [ -n "$key" ] || continue
      _line "$key" "$file"
    done
