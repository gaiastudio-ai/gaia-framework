#!/usr/bin/env bash
# pii-detector.sh — GAIA review-common Phase 3C PII detector.
#
# Purpose
# -------
# Deterministic scanner that flags hardcoded PII patterns in source files and
# emits a single `analysis-results.json`-shaped check fragment on stdout.
#
# Detected PII categories (rule values):
#   - email           : email-address pattern
#   - ssn             : US Social Security Number (NNN-NN-NNNN)
#   - credit-card     : 13-19 digit sequence with Luhn-plausible heuristic
#   - phone           : E.164 / North American phone numbers
#   - ip-address      : IPv4 / IPv6 literals in string contexts
#   - iban            : IBAN (regime-loaded — only active when GDPR declared)
#   - regime-not-used : a declared compliance regime whose patterns this check
#                       did not use
#   - not-scanned     : something in a folder that is not read on purpose: a
#                       link that leads out of the folder or to nothing, a pipe
#
# Severity policy:
#   - Critical : PII pattern in non-test source file
#   - Medium   : PII pattern in a test file (path matches /__tests__/, .test.,
#                .spec., ...), regime-not-used and not-scanned
#
# Regime-aware loading:
#   The script reads `GAIA_COMPLIANCE_REGIMES` (comma-separated regime keys),
#   then for each key looks up `<plugin_root>/rubrics/regimes/<regime>.json`.
#   When that file has `privacy.patterns`, each of them runs as another rule.
#   Each pattern has an `example` that it must find before it counts as run.
#
#   A regime with privacy patterns that only the project configuration declares
#   is not used yet, and a declared regime without a regime file cannot be. Both
#   are named by a finding `regime-not-used`, so the result never looks like a
#   full check. When it cannot be read whether a regime is declared, the check
#   is errored. `GAIA_RESOLVE_CONFIG` may name a configuration reader that is
#   asked first (`--field compliance.regimes`).
#
# Output (stdout): a single check fragment of the canonical Phase 3A shape:
#
#   {"name":"pii-detector","scope":"file","status":"passed|failed|errored",
#    "error_reason":"... (only when errored)",
#    "findings":[{"file":..., "line":..., "severity":..., "rule":...,
#                 "message":..., "blocking":false, "category":"privacy-pii"}]}
#
# Exit codes:
#   0  the scan is complete (also with findings)
#   1  caller error (unknown flag, no path given)
#   2  the check is errored: a rule could not run, or a path could not be read
#      to its end, also when that happens during the scan. The error_reason
#      names it; the findings of everything else are kept.
#
# POSIX discipline: bash + set -euo pipefail + LC_ALL=C; macOS bash 3.2 + BSD
# awk compatible (no associative arrays, no 3-arg match); no jq dependency.
# The awk programs have no interval expressions: mawk, the default awk of Debian
# and Ubuntu, stops at some of them and matches others too short.

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="pii-detector.sh"

die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

usage() {
  cat <<USAGE
$SCRIPT_NAME — Phase 3C PII detector.

Usage:
  $SCRIPT_NAME <path>...
  $SCRIPT_NAME --file-list <listfile>
  $SCRIPT_NAME --help

Detects: email, ssn, credit-card, phone, ip-address (base) + regime-loaded
patterns (e.g. iban under GDPR).

Severity:
  Critical for non-test source files; Medium for files matching test patterns.

Regime loading via env GAIA_COMPLIANCE_REGIMES (comma-separated regime keys).
A declared regime that is not used is named by a finding regime-not-used.

Emits a single analysis-results.json checks[] fragment to stdout.
Exit 0 when the scan is complete (including when findings are non-empty).
Exit 2 with status errored when a rule could not run or a path could not be
read; leave deleted files out of a file list.
USAGE
}

# ---------- arg parsing ----------

PATHS=()
FILE_LIST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --file-list)
      [ $# -ge 2 ] || die "--file-list requires a path"
      FILE_LIST="$2"; shift 2 ;;
    --) shift; while [ $# -gt 0 ]; do PATHS+=("$1"); shift; done ;;
    -*) die "unknown flag: $1" ;;
    *) PATHS+=("$1"); shift ;;
  esac
done
[ -n "$FILE_LIST" ] || [ "${#PATHS[@]}" -gt 0 ] || die "no path given"
[ -z "$FILE_LIST" ] || [ -f "$FILE_LIST" ] || die "file list not found: $FILE_LIST"

# Plugin root for the library and the regime files (the script lives at
# <root>/scripts/review-common/security/).
PLUGIN_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"

# shellcheck source=../../lib/detector-steps.sh
. "$PLUGIN_ROOT/scripts/lib/detector-steps.sh"
detector_begin pii-detector privacy-pii medium

# ---------- discover input files ----------

# shellcheck disable=SC2034  # read by the shared frame
DETECTOR_NAMES=('*.ts' '*.tsx' '*.js' '*.jsx' '*.py' '*.go' '*.java' '*.kt'
  '*.rb' '*.rs' '*.php' '*.cs' '*.scala' '*.swift' '*.m' '*.mm')

[ -z "$FILE_LIST" ] || detector_add_list "$FILE_LIST"
for p in ${PATHS[@]+"${PATHS[@]}"}; do
  detector_add_path "$p"
done

# ---------- rules ----------
# Each rule reads the file on stdin and prints the number of each line it finds,
# with a message of its own where the rule has more than one.

rule_email() {
  # One character before the @ is enough; a + there would make an awk try every
  # start of a long word up to its end.
  detector_awk '# rule email
    /[A-Za-z0-9._%+-]@[A-Za-z0-9.-]+\.[A-Za-z][A-Za-z]/ { print NR }
  '
}

rule_ssn() {
  # Strict ###-##-####
  detector_awk '# rule ssn
    /(^|[^0-9-])[0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][0-9][0-9]([^0-9-]|$)/ { print NR }
  '
}

rule_credit_card() {
  # A run of digits is taken as a whole: 13 to 19 of them with a right Luhn
  # check digit. From the right every second digit is doubled, minus 9 above 9.
  # A long line is taken in pieces, so that the time grows with its length and
  # not with the square of it. A run at the end of a piece goes to the next one;
  # from 20 digits on it is no card number, however many follow.
  detector_awk '# rule credit-card
    function luhn(digits,    n, i, d, sum) {
      n = length(digits)
      sum = 0
      for (i = 1; i <= n; i++) {
        d = substr(digits, n - i + 1, 1) + 0
        if (i % 2 == 0) { d = d * 2; if (d > 9) d = d - 9 }
        sum += d
      }
      return sum % 10 == 0
    }
    function cards(rest,    digits) {
      while (match(rest, /[0-9]+/)) {
        digits = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        if (length(digits) >= 13 && length(digits) <= 19 && luhn(digits)) print NR
      }
    }
    $0 !~ /[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]/ { next }
    {
      size = length($0)
      held = ""
      for (at = 1; at <= size; at += 2000) {
        part = held substr($0, at, 2000)
        held = ""
        if (at + 2000 <= size) {
          end = length(part)
          n = 0
          while (n < 20 && n < end && substr(part, end - n, 1) ~ /[0-9]/) n++
          held = substr(part, end - n + 1)
          if (n < 20) part = substr(part, 1, end - n)
        }
        if (part ~ /[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]/) cards(part)
      }
    }
  '
}

rule_phone() {
  # E.164 + North American (10-11 digits with separators)
  detector_awk '# rule phone
    /\+[1-9][0-9][0-9][0-9][0-9][0-9][0-9]/ {
      print NR "\thardcoded phone-number (E.164) pattern"
      next
    }
    /\(?[2-9][0-9][0-9]\)?[-. ][0-9][0-9][0-9][-. ][0-9][0-9][0-9][0-9]/ {
      print NR "\thardcoded phone-number (NANP) pattern"
    }
  '
}

rule_ip_address() {
  # IPv4: four groups of 1 to 3 digits in a row. IPv6: five or more groups of 1
  # to 4 hex digits in a row; a longer group can only begin or end such a row.
  # Six or more groups that all have two digits are no IPv6 address but a MAC
  # address, an EUI-64 or a fingerprint. Each pattern says it in one piece, so
  # that the time grows with the length of a line and not with the square of it.
  local d='[0-9][0-9]?[0-9]?' h='[0-9a-fA-F]' no='[^0-9a-fA-F]' none='[^0-9a-fA-F:]' g odd row mixed five
  g="$h$h?$h?$h?"
  # A group that has not two digits.
  odd="($h|$h$h$h$h?)"
  row="$h:$g:$g:$g:$h"
  # Five groups in a row, one of them odd: the first, one in the middle, the last.
  mixed="(^|$no)$row|$h$h$row|$h:$odd:$g:$g:$h|$h:$g:$odd:$g:$h|$h:$g:$g:$odd:$h|$row($no|$)|$row$h$h"
  # Five pairs and no sixth group beside them.
  five="(^|$none|(^|$no):)$h$h:$h$h:$h$h:$h$h:$h$h($|$none|:($|$no))"
  detector_awk '# rule ip-address
    /(^|[^0-9])'"$d\\.$d\\.$d\\.$d"'([^0-9]|$)/ { print NR "\thardcoded IPv4 literal" }
    /'"$row"'/ && /'"$mixed|$five"'/ { print NR "\thardcoded IPv6 literal" }
  '
}

# The pattern is data of a regime file.
rule_regime() {
  detector_awk '$0 ~ re { print NR }' -v re="$1"
}

detector_add_rule "rule email" email "hardcoded email-address pattern" rule_email <<'SAMPLE'
+to = "alice@mail.example.com"
-to = "alice@example"
SAMPLE
detector_add_rule "rule ssn" ssn "hardcoded SSN pattern" rule_ssn <<'SAMPLE'
+123-45-6789
+id = "123-45-6789";
-id = "1123-45-6789";
-id = "123-45-67890";
SAMPLE
detector_add_rule "rule credit-card" credit-card "hardcoded credit-card pattern (Luhn-valid)" rule_credit_card <<'SAMPLE'
+card = "4111111111111111";
-card = "4111111111111112";
+4222222222222
-41111111111111110000
2a 378282246310005 b 4111111111111111
SAMPLE
detector_add_rule "rule phone" phone "" rule_phone <<'SAMPLE'
+call "+14155551234"
-call "+14155"
+(415) 555-1234
-415-555-12
SAMPLE
detector_add_rule "rule ip-address" ip-address "" rule_ip_address <<'SAMPLE'
+host = "192.168.1.42";
-version = "1.2.3";
+2001:0db8:85a3:0000:0000:8a2e:0370:7334
-aa:bb:cc:dd:ee:ff
-12:30:45
+10:20:30:40:50
SAMPLE

# ---------- compliance regimes ----------

# Prints `rule<TAB>regex<TAB>example` for each entry of privacy.patterns, then
# END. We do not parse generic JSON: the regime files have one key on each line
# (see rubrics/regimes/gdpr.json). Anything else in that block, and an entry
# without all three values, is printed as BAD with its line number.
regime_patterns() {
  awk '
    function bad() { print "BAD\t" NR }
    !privacy && /"privacy"[ \t]*:/ {
      if ($0 ~ /\{[ \t]*$/) privacy = 1; else bad()
      next
    }
    privacy && !list && /"patterns"[ \t]*:/ {
      if ($0 ~ /\[[ \t]*$/) list = 1
      else if ($0 !~ /\[[ \t]*\][ \t]*,?[ \t]*$/) bad()
      next
    }
    privacy && !list && /^[ \t]*\}/ { privacy = 0 }
    !list || /^[ \t]*$/ { next }
    /^[ \t]*\][ \t]*,?[ \t]*$/ { list = 0; next }
    /^[ \t]*\{[ \t]*$/ { rule = regex = example = ""; next }
    /^[ \t]*\}[ \t]*,?[ \t]*$/ {
      if (rule == "" || regex == "" || example == "") bad()
      else print rule "\t" regex "\t" example
      next
    }
    /^[ \t]*"[a-z_]+"[ \t]*:[ \t]*".*"[ \t]*,?[ \t]*$/ {
      key = value = $0
      sub(/^[ \t]*"/, "", key); sub(/".*$/, "", key)
      sub(/^[ \t]*"[a-z_]+"[ \t]*:[ \t]*"/, "", value); sub(/"[^"]*$/, "", value)
      if (key == "rule") rule = value
      else if (key == "regex") regex = value
      else if (key == "example") example = value
      next
    }
    { bad() }
    END { if (list) bad(); print "END" }
  '
}

LOADER_PROVED=""
prove_loader() {
  LOADER_PROVED=no
  detector_prove "regime patterns" $'one\t[0-9]{11}\t12345678901\ntwo\ta"b\ta"b\nBAD\t15\nEND' regime_patterns <<'SAMPLE' && LOADER_PROVED=yes
{ "metadata": {
  "privacy": {
    "patterns": [
      {
        "rule": "one",
        "regex": "[0-9]{11}",
        "example": "12345678901"
      },
      {
        "rule": "two", "regex": "x",
        "rule": "two",
        "regex": "a"b",
        "example": "a"b"
      },
      { "rule": "three" }
    ]
  } },
  "rule": "four"
}
SAMPLE
  return 0
}

# regime_file <regime> — the path of its regime file. A key with any other
# character than these has none.
regime_file() {
  case "$1" in
    *[!a-z0-9.-]*) return 1 ;;
  esac
  [ -f "$PLUGIN_ROOT/rubrics/regimes/$1.json" ] || return 1
  printf '%s\n' "$PLUGIN_ROOT/rubrics/regimes/$1.json"
}

# not_used <regime> <file> <reason>
not_used() {
  detector_finding "$2" 0 medium regime-not-used "compliance regime $1 was not used by this check: $3"
}

# load_regime <regime> <where> — <where> is `variable`, or the configuration
# file that declares the regime.
load_regime() {
  local regime="$1" where="$2" file rule regex example unused=0 ended=0
  if ! file="$(regime_file "$regime")"; then
    not_used "$regime" "rubrics/regimes" "there is no regime file for it"
    return 0
  fi
  [ -n "$LOADER_PROVED" ] || prove_loader
  [ "$LOADER_PROVED" = yes ] || return 0
  detector_due
  detector_run "regime patterns of $regime" "$file" regime_patterns || return 0
  cp "$DETECTOR_ROWS" "$DETECTOR_DIR/patterns"
  while IFS=$'\t' read -r rule regex example; do
    case "$rule" in
      END) ended=1 ;;
      BAD) detector_error "regime patterns of $regime: line $regex of ${file##*/} is no complete pattern entry" ;;
      *)
        if [ "$where" != variable ]; then
          unused=1
        else
          detector_add_rule "rule $rule of regime $regime" "$rule" "hardcoded $rule pattern (regime)" \
            rule_regime "$regex" <<< "+$example"$'\n-'
        fi ;;
    esac
  done < "$DETECTOR_DIR/patterns"
  if [ "$ended" -eq 1 ]; then
    detector_done
  else
    detector_error "regime patterns of $regime: ${file##*/} was not read to its end"
  fi
  [ "$unused" -eq 0 ] \
    || not_used "$regime" "$where" "the project configuration declares it, and its privacy patterns were not loaded"
}

# configuration_below <root> — the configuration files of one root. A folder that
# may not be entered could hold one, and a link that leads nowhere is one.
configuration_below() {
  local root="${1%/}" dir
  for dir in "$root/.gaia" "$root/.gaia/config" "$root/config"; do
    [ ! -d "$dir" ] || [ -x "$dir" ] || detector_error "compliance regimes: folder $dir cannot be entered"
  done
  for dir in "$root/.gaia/config" "$root/config"; do
    if [ -z "$CONFIG_SHARED" ] && { [ -e "$dir/project-config.yaml" ] || [ -L "$dir/project-config.yaml" ]; }; then
      CONFIG_SHARED="$dir/project-config.yaml"
    fi
    if [ -z "$CONFIG_LOCAL" ] && { [ -e "$dir/global.yaml" ] || [ -L "$dir/global.yaml" ]; }; then
      CONFIG_LOCAL="$dir/global.yaml"
    fi
  done
}

# The configuration files of the project: CONFIG_SHARED and CONFIG_LOCAL, empty
# when there is none. Same order as resolve-config.sh; the folders above the
# current one are searched too.
find_configuration() {
  local root seen=""
  CONFIG_SHARED="${GAIA_SHARED_CONFIG:-}"
  CONFIG_LOCAL="${GAIA_LOCAL_CONFIG:-}"
  for root in "${PROJECT_ROOT:-}" "${CLAUDE_PROJECT_ROOT:-}" "$PWD"; do
    [ -n "$root" ] && [ "$root" != "$seen" ] || continue
    seen="$root"
    configuration_below "$root"
  done
  root="$PWD"
  if [ -z "${GAIA_NO_PROJECT_WALKUP:-}" ]; then
    while [ -z "$CONFIG_SHARED" ] && [ "$root" != / ] && [ "$root" != "${HOME:-}" ]; do
      root="$(dirname "$root")"
      configuration_below "$root"
    done
  fi
}

# mentions_regimes <file> — needs no tool, so a project without regimes depends
# on none.
mentions_regimes() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      '#'*) ;;
      *regimes*) return 0 ;;
    esac
  done < "$1"
  return 1
}

# may_declare_regimes <file> — a closer look, for a computer without yq. An
# empty list declares nothing, and neither does a comment behind a value; that
# is cut off only on a line without a quote, where nothing else can look like it.
may_declare_regimes() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      *[\"\']*) ;;
      *[[:space:]]'#'*) line="${line%%[[:space:]]#*}" ;;
    esac
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
      '#'*|'regimes: []') ;;
      *regimes*) return 0 ;;
    esac
  done < "$1"
  return 1
}

# regimes_of <file> — set REGIMES to what the file declares. Returns 1 when
# that cannot be read.
regimes_of() {
  local file="$1" kind
  REGIMES=""
  if [ ! -f "$file" ] || [ ! -r "$file" ]; then
    detector_error "compliance regimes: $file cannot be read"
    return 1
  fi
  mentions_regimes "$file" || return 0
  if [ -n "${GAIA_RESOLVE_CONFIG:-}" ]; then
    REGIMES="$("$GAIA_RESOLVE_CONFIG" --field compliance.regimes)" || {
      detector_error "compliance regimes: $GAIA_RESOLVE_CONFIG could not read them from $file"
      return 1
    }
    [ -z "$REGIMES" ] || return 0
  fi
  if ! command -v yq >/dev/null 2>&1; then
    may_declare_regimes "$file" || return 0
    detector_error "compliance regimes: yq is needed to read them from $file and is not installed"
    return 1
  fi
  kind="$(yq -r '.compliance.regimes | type' "$file")" || kind=unreadable
  case "$kind" in
    '!!null'|null) return 0 ;;
    '!!seq'|array) REGIMES="$(yq -r '.compliance.regimes[]' "$file")" && return 0 ;;
  esac
  detector_error "compliance regimes: $file does not hold a readable list"
  return 1
}

SEEN_REGIMES=","
# load_regimes <list> <where> — the list is separated by commas or lines.
load_regimes() {
  local regime
  while IFS= read -r regime; do
    regime="${regime#"${regime%%[![:space:]\"\']*}"}"
    regime="${regime%"${regime##*[![:space:]\"\']}"}"
    [ -n "$regime" ] || continue
    case "$SEEN_REGIMES" in *",$regime,"*) continue ;; esac
    SEEN_REGIMES="$SEEN_REGIMES$regime,"
    load_regime "$regime" "$2"
  done <<< "${1//,/$'\n'}"
}

load_regimes "${GAIA_COMPLIANCE_REGIMES:-}" variable

find_configuration
REGIMES=""
# A list in the local file takes the place of the one in the shared file.
if [ -n "$CONFIG_LOCAL" ] && regimes_of "$CONFIG_LOCAL" && [ -n "$REGIMES" ]; then
  load_regimes "$REGIMES" "$CONFIG_LOCAL"
elif [ -n "$CONFIG_SHARED" ] && regimes_of "$CONFIG_SHARED"; then
  load_regimes "$REGIMES" "$CONFIG_SHARED"
fi

# ---------- file classification: test vs source ----------

# shellcheck disable=SC2034  # read by the shared frame
severity_of() {
  SEVERITY=medium
  # File-name based test markers (filename, not path).
  case "${1##*/}" in
    *.test.*|*.spec.*|*_test.*|test_*.py|*Test.java|*Tests.java)
      return 0 ;;
  esac
  # Path-based test markers — only count `__tests__/` (an unambiguous test
  # marker) on the path. We do NOT count `test/` or `tests/` anywhere on the
  # path because routine staging dirs (e.g. `bats-run-.../test/N/`, CI temp
  # dirs) collide with that pattern. Trade-off: a project with `tests/` as a
  # source directory is matched by filename markers instead.
  case "$1" in
    */__tests__/*) return 0 ;;
  esac
  SEVERITY=critical
}

# ---------- main scan ----------

detector_scan severity_of
detector_finish
