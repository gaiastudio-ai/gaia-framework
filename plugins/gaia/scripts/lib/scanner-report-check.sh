#!/usr/bin/env bash
# scanner-report-check.sh — did a scanner really finish? Sourced, not run.
#
# A scanner that crashed looks like a clean one when only its exit code or its
# (empty) output is read: exit 1 of osv-scanner and gitleaks means "found
# something" as well as "crashed". Only a valid report proves a scan. The
# scanner adapters, scanner-evidence.sh, scanner-evidence-status.sh and the
# review packet builder all use this one check.
#
# Tools are named by their adapter: osv-scanner, semgrep, gitleaks, checkov,
# pa11y-a11y, owasp-dependency-check.
#
# Sourcing changes no shell options. Works with bash 3.2.

# Longest part of a tool's error output that is kept, in bytes.
_SCANNER_ERROR_MAX=1000

# scanner_jq <jq arguments>
# Like jq, but the values of --arg and --argjson reach it by file. Linux allows
# 128 KB for one argument, and a report, its findings or a list of files can be
# longer. Use it for every value that grows with the report or the project. The
# first argument that is no option is the program.
scanner_jq() {
  local dir name i=0 rc=0 program="" unpack="" args=()
  dir="$(mktemp -d "${TMPDIR:-/tmp}/scanner-jq-XXXXXX")" || return 1
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --arg|--argjson)
        i=$((i + 1))
        name="$2"
        # printf is part of the shell, so the limit does not apply to it.
        printf '%s' "$3" > "$dir/$i" || rc=1
        if [ "$1" = "--arg" ]; then
          args+=(--rawfile "$name" "$dir/$i")
        else
          args+=(--slurpfile "$name" "$dir/$i")
          unpack="${unpack}(if (\$${name} | length) == 1 then \$${name}[0]"
          unpack="$unpack else error(\"$name is not one JSON value\") end) as \$${name} | "
        fi
        shift 3 ;;
      --rawfile|--slurpfile) args+=("$1" "$2" "$3"); shift 3 ;;
      -*) args+=("$1"); shift ;;
      *)
        if [ -z "$program" ]; then program="$1"; args+=("$unpack$1"); else args+=("$1"); fi
        shift ;;
    esac
  done
  [ "$rc" -ne 0 ] || jq "${args[@]}" || rc=$?
  rm -rf "${dir:?}"
  return "$rc"
}

# scanner_report_valid <tool> <file>
# 0 when the file holds exactly one JSON document of the shape this tool
# writes. An empty list is valid: it is what a clean scan leaves behind. Every
# entry must have the fields that name a finding or a scanned file. Without that
# a list of something else would count as a scan.
scanner_report_valid() {
  [ -r "$2" ] || return 1
  # checkov writes one result object, a list of them, or, when no file
  # matches, a short summary with counters.
  jq -s -e --arg tool "$1" '
    def text(f): f | type == "string";
    def entries(f): type == "array" and all(.[]; type == "object" and f);
    def optional(f): . == null or f;
    def checkov_result:
      type == "object" and
      ((.results | type == "object" and (.failed_checks | entries(text(.check_id) and text(.file_path))))
       or ((.passed | type == "number") and (.failed | type == "number")));
    length == 1 and (.[0] |
      if $tool == "osv-scanner" then
        type == "object" and (.results | entries(
          (.source | type == "object" and text(.path))
          and (.packages | entries((.package | type == "object" and text(.name))
            and (.vulnerabilities | optional(entries(text(.id))))))))
      elif $tool == "semgrep" then
        type == "object" and (.results | entries(text(.check_id) and text(.path)
          and (.start | type == "object" and (.line | type == "number"))
          and (.extra | type == "object" and text(.severity) and text(.message))))
      elif $tool == "gitleaks" then
        entries(text(.RuleID) and text(.File))
      elif $tool == "pa11y-a11y" then
        entries(text(.code) and text(.type) and text(.message))
      elif $tool == "checkov" then
        checkov_result or (type == "array" and length > 0 and all(.[]; checkov_result))
      elif $tool == "owasp-dependency-check" then
        type == "object" and (.dependencies | entries(text(.fileName)
          and (.vulnerabilities | optional(entries(text(.name))))))
      else false end)' "$2" >/dev/null 2>&1
}

# scanner_judge <tool> <exit code> <report file>
# Decide whether the scan counts. Sets
#   SCANNER_PROBLEM    empty when it counts, otherwise what is wrong
#   SCANNER_NO_REPORT  true when there is no valid report
# Returns 0 when the scan counts.
# shellcheck disable=SC2034  # both variables are read by the caller
scanner_judge() {
  local tool="$1" rc="$2" file="$3" found_rc=0
  SCANNER_PROBLEM=""
  SCANNER_NO_REPORT=false
  if ! scanner_report_valid "$tool" "$file"; then
    SCANNER_NO_REPORT=true
    if [ -s "$file" ]; then
      SCANNER_PROBLEM="exit $rc, no valid report (not the JSON this tool writes)"
    else
      SCANNER_PROBLEM="exit $rc, no valid report (missing or empty)"
    fi
    return 1
  fi
  [ "$rc" -ne 0 ] || return 0
  # The exit code with which the tool says that it found something.
  case "$tool" in
    osv-scanner|gitleaks) found_rc=1 ;;
    pa11y-a11y) found_rc=2 ;;
  esac
  if [ "$rc" -ne "$found_rc" ]; then
    SCANNER_PROBLEM="exit $rc"
    return 1
  fi
  if ! jq -e 'if type == "object" then any(.results[].packages[]; (.vulnerabilities // []) | length > 0)
              else length > 0 end' "$file" >/dev/null 2>&1; then
    SCANNER_PROBLEM="exit $rc means findings, but the report has none"
    return 1
  fi
  return 0
}

# scanner_error_tail <file>: the last part of an error output on one line,
# without colour codes, control characters and hidden characters.
scanner_error_tail() {
  local esc c1 hidden
  esc="$(printf '\033')"
  # The bytes of U+0080 to U+009F, and of the soft hyphen, the zero width space,
  # direction marks, line and paragraph separators, word joiner and its
  # neighbours, byte order mark and tags.
  c1="$(printf '\302[\200-\237]')"
  hidden="$(printf '\302\255|\330\234|\342\200[\213\216\217\250-\256]|\342\201[\240-\257]')"
  hidden="$hidden|$(printf '\357\273\277|\363\240[\200\201][\200-\277]')"
  [ -r "$1" ] || return 0
  LC_ALL=C sed -E -e "s/${esc}\[[0-9;]*[A-Za-z]//g" -e "s/${c1}|${hidden}/ /g" "$1" 2>/dev/null \
    | LC_ALL=C tr -d '\000' \
    | LC_ALL=C tr -s '\001-\040\177' ' ' \
    | LC_ALL=C tail -c "$_SCANNER_ERROR_MAX" \
    | LC_ALL=C sed -e 's/^ //' -e 's/ $//'
}

# scanner_detail <problem> <error output file>: both in one line.
scanner_detail() {
  local text; text="$(scanner_error_tail "$2")"
  printf '%s' "$1${text:+: $text}"
}

# scanner_record <exit code> <detail> [<scan json file>]
# Hand the outcome to scanner-evidence.sh, which names the file in
# GAIA_SCANNER_RECORD_OUT and copies it into the evidence manifest. An empty
# detail means the scan counts. Without that variable nothing is written.
scanner_record() {
  [ -n "${GAIA_SCANNER_RECORD_OUT:-}" ] || return 0
  local scan="${3:-/dev/null}"
  scanner_jq -nc --argjson rc "$1" --arg detail "$2" --slurpfile scan "$scan" \
    '{error: (if $detail == "" then null else {exit_code: $rc, detail: $detail} end),
      scan: ($scan[0] // null)}' > "$GAIA_SCANNER_RECORD_OUT"
}

# scanner_fragment_proven <adapter> <fragment file>
# For a scan that is recorded as good: does its fragment show that? 1 when the
# fragment is not readable, belongs to another scanner, does not say "passed",
# or holds a raw report that is empty or not readable. A fragment without a
# raw report gives 0. Of a scanner that is not in the list below only the JSON
# is checked.
scanner_fragment_proven() {
  case "$1" in
    osv-scanner|semgrep|gitleaks|checkov|pa11y-a11y) ;;
    *) jq -e . "$2" >/dev/null 2>&1; return ;;
  esac
  jq -e --arg n "$1" 'type == "object" and .name == $n and .status == "passed"' \
    "$2" >/dev/null 2>&1 || return 1
  jq -e 'has("raw")' "$2" >/dev/null 2>&1 || return 0
  jq -j '.raw | if type == "string" then . else tojson end' "$2" 2>/dev/null \
    | scanner_report_valid "$1" /dev/stdin
}

# scanner_file_sha256 <file>
scanner_file_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum < "$1" | cut -d' ' -f1
  else
    shasum -a 256 < "$1" | cut -d' ' -f1
  fi
}

# scanner_scan_notes: read one adapter entry of an evidence manifest from
# stdin and print what a reviewer must know about the scan, one note per line.
scanner_scan_notes() {
  jq -r '
    if .name != "osv-scanner" or .state == "not_applicable" then empty
    elif .scan == null then
      "lock files scanned: not recorded",
      "packages of the lock files not counted (evidence of an older version)"
    else .scan |
      # First, so that nobody takes the scan for a complete one.
      (if ((.packages_not_looked_up // []) | length) > 0 then
         "\(.packages_not_looked_up | length) package\(if (.packages_not_looked_up | length) == 1 then "" else "s" end) not looked up: "
         + (.packages_not_looked_up | (.[:10] | join(", ")) + (if length > 10 then " and \(length - 10) more" else "" end))
       else empty end),
      (if .call_analysis == "off" then
         "scanned without call analysis (second try): findings may be in code that is never called"
       else empty end),
      (if .first_failure != null then "first try failed: " + (.first_failure.detail // "") else empty end),
      "lock files expected: " + ((.lockfiles_expected // []) | join(", ")),
      "lock files scanned: " + ((.lockfiles_scanned // []) | join(", ")),
      (if ((.lockfiles_without_packages // []) | length) > 0 then
         "scanned, 0 packages: " + (.lockfiles_without_packages | join(", "))
       else empty end),
      (if .filtered != null then
         "\(.filtered.count) finding\(if .filtered.count == 1 then "" else "s" end) filtered by \(.filtered.by)"
       else empty end),
      (if .filter_files != null then
         "filter file in use: \(.filter_files) (osv-scanner 2 can leave out packages and findings by it without a number)"
       else empty end),
      (if ((.packages_taken_out // []) | length) > 0 then
         "packages taken out by a filter file, not looked up: " + (.packages_taken_out
           | (.[:10] | join(", ")) + (if length > 10 then " and \(length - 10) more" else "" end))
       else empty end),
      (if ((.packages_of_the_project // []) | length) > 0 then
         "packages of the project itself, not looked up: " + (.packages_of_the_project
           | (.[:10] | join(", ")) + (if length > 10 then " and \(length - 10) more" else "" end))
       else empty end),
      (if ((.lockfiles_not_supported // []) | length) > 0 then
         "files the scanner does not read: " + (.lockfiles_not_supported | join(", "))
       else empty end),
      (if .lockfiles_not_counted == null then
         "packages of the lock files not counted (evidence of an older version)"
       else empty end),
      (if ((.lockfiles_not_counted // []) | length) > 0 then
         "packages not counted: " + (.lockfiles_not_counted | join(", "))
       else empty end),
      (if ((.lockfiles_scanned_twice // []) | length) > 0 then
         "packages looked up from a list of their own: " + (.lockfiles_scanned_twice | join(", "))
       else empty end),
      (if ((.lockfiles_incomplete // []) | length) > 0 then
         "packages missing in the report: " + (.lockfiles_incomplete | join("; "))
       else empty end),
      (if ((.packages_without_version // []) | length) > 0 then
         "packages from a folder, an address or a code repository, or without a version, not checked for certain: " + (.packages_without_version | join("; "))
       else empty end)
    end' 2>/dev/null || true
}
