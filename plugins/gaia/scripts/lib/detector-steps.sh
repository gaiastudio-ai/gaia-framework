#!/usr/bin/env bash
# detector-steps.sh — shared frame for source scanners that print one check.
#
# A scanner runs several steps (rules, loaders), most of them awk programs. The
# one rule of this file: a step counts as run only when it proved it. Every step
# first has to find its own built-in sample, exactly, and then has to end with
# exit 0 for every file. Steps due and steps proved are counted, and only when
# both are equal is the check `passed` or `failed`. In every other case it is
# `errored`, with an error_reason that names the step, the findings so far are
# kept, and the exit code is 2. That covers a program that stops, one that
# misses a match, and one that prints nothing and exits 0.
#
# The check itself is written by bash alone, so a broken awk can be reported.
# A scanner that ends early still prints one errored check.
#
# Sourceable, sets no shell options. bash 3.2 compatible.
#
# Usage:
#   detector_begin <check name> <category>               DETECTOR_DIR is a folder
#                                                         of its own, removed at the end
#   detector_prove_rule <step> <command...>  < sample     sets up a rule
#   detector_run_rule <step> <rule> <severity> <file> <message> <command...>
#   detector_finish                                       prints the check, exits
#
# A rule command reads the file on stdin and prints one row for each finding:
# the line number, or the line number, a tab and a message.
#
# In a sample every line begins with one character: how many rows the rule has
# to print for it. `-` stands for none and `+` for one.

_DS_DUE=0
_DS_PROVED=0
_DS_REASONS=""
_DS_NAMED=0
_DS_FINDINGS=0
_DS_PRINTED=0
DETECTOR_DIR=""
# Reasons beyond this number are counted, not written out.
_DS_MAX_REASONS=20

# detector_json_text <text> — set JSON_TEXT to the text as it stands between the
# quotes of a JSON string.
detector_json_text() {
  local text="$1" char i
  case "$text" in
    *[\"\\[:cntrl:]]*) ;;
    *) JSON_TEXT="$text"; return 0 ;;
  esac
  JSON_TEXT=""
  for ((i = 0; i < ${#text}; i++)); do
    char="${text:$i:1}"
    case "$char" in
      '"') JSON_TEXT="$JSON_TEXT"'\"' ;;
      '\') JSON_TEXT="$JSON_TEXT"'\\' ;;
      [[:cntrl:]])
        printf -v char '\\u%04x' "'$char"
        JSON_TEXT="$JSON_TEXT$char" ;;
      *) JSON_TEXT="$JSON_TEXT$char" ;;
    esac
  done
}

# detector_error <reason> — something due was not done.
detector_error() {
  _DS_DUE=$((_DS_DUE + 1))
  _DS_NAMED=$((_DS_NAMED + 1))
  [ "$_DS_NAMED" -le "$_DS_MAX_REASONS" ] || return 0
  _DS_REASONS="${_DS_REASONS:+$_DS_REASONS; }$1"
}

# detector_finding <file> <line> <severity> <rule> <message>
detector_finding() {
  local file message
  detector_json_text "$1"; file="$JSON_TEXT"
  detector_json_text "$5"; message="$JSON_TEXT"
  detector_json_text "$4"
  [ "$_DS_FINDINGS" -eq 0 ] || printf ',' >> "$DETECTOR_DIR/findings"
  printf '{"file":"%s","line":%s,"severity":"%s","rule":"%s","message":"%s","blocking":false,"category":"%s"}' \
    "$file" "$2" "$3" "$JSON_TEXT" "$message" "$_DS_CATEGORY" >> "$DETECTOR_DIR/findings"
  _DS_FINDINGS=$((_DS_FINDINGS + 1))
}

# detector_run <step> <input file> <command...> — run one step; its rows are in
# DETECTOR_ROWS. Returns 1 and records the reason when the step did not end well.
detector_run() {
  local step="$1" input="$2" rc=0
  shift 2
  DETECTOR_ROWS="$DETECTOR_DIR/rows"
  "$@" < "$input" > "$DETECTOR_ROWS" || rc=$?
  if [ "$rc" -ne 0 ]; then
    detector_error "$step could not run on ${_DS_INPUT_NAME:-$input}: exit $rc"
    return 1
  fi
  _DS_DUE=$((_DS_DUE + 1))
  _DS_PROVED=$((_DS_PROVED + 1))
}

# detector_prove <step> <expected rows> <command...> — the sample is on stdin.
# Returns 1 when the step does not print exactly the expected rows.
detector_prove() {
  local step="$1" expected="$2" rows
  shift 2
  cat > "$DETECTOR_DIR/sample"
  _DS_INPUT_NAME="its built-in sample"
  detector_run "$step" "$DETECTOR_DIR/sample" "$@" || { _DS_INPUT_NAME=""; return 1; }
  _DS_INPUT_NAME=""
  rows="$(cat "$DETECTOR_ROWS")"
  [ "$rows" = "$expected" ] && return 0
  detector_error "$step did not find its built-in sample"
  return 1
}

# detector_prove_rule <step> <command...> — the marked sample is on stdin.
detector_prove_rule() {
  local step="$1" line number=0 count sample="" expected=""
  shift
  while IFS= read -r line; do
    number=$((number + 1))
    sample="$sample${line#?}"$'\n'
    case "$line" in
      -*) count=0 ;;
      +*) count=1 ;;
      *) count="${line%"${line#?}"}" ;;
    esac
    while [ "$count" -gt 0 ]; do
      expected="${expected:+$expected$'\n'}$number"
      count=$((count - 1))
    done
  done
  detector_prove "$step" "$expected" _detector_row_numbers "$@" <<< "${sample%$'\n'}"
}

# Only the line numbers of a rule's rows, without hiding its exit code.
_detector_row_numbers() {
  local number rest
  "$@" > "$DETECTOR_DIR/sample-rows" || return $?
  while IFS=$'\t' read -r number rest; do
    printf '%s\n' "$number"
  done < "$DETECTOR_DIR/sample-rows"
}

# detector_run_rule <step> <rule> <severity> <file> <message> <command...>
# A row without a message of its own gets <message>.
detector_run_rule() {
  local step="$1" rule="$2" severity="$3" file="$4" default="$5" number message
  shift 5
  detector_run "$step" "$file" "$@" || return 0
  while IFS=$'\t' read -r number message; do
    case "$number" in
      ''|*[!0-9]*) detector_error "$step printed no line number for $file"; return 0 ;;
    esac
    detector_finding "$file" "$number" "$severity" "$rule" "${message:-$default}"
  done < "$DETECTOR_ROWS"
}

_detector_print() {
  local status="$1" reason=""
  if [ "$status" = errored ]; then
    [ "$_DS_NAMED" -le "$_DS_MAX_REASONS" ] \
      || _DS_REASONS="$_DS_REASONS; and $((_DS_NAMED - _DS_MAX_REASONS)) more"
    detector_json_text "$_DS_REASONS"
    reason="\"error_reason\":\"$JSON_TEXT\","
  fi
  _DS_PRINTED=1
  {
    printf '{"name":"%s","scope":"file","status":"%s",%s"findings":[' "$_DS_NAME" "$status" "$reason"
    if [ -n "$DETECTOR_DIR" ] && [ -f "$DETECTOR_DIR/findings" ]; then
      cat "$DETECTOR_DIR/findings"
    fi
    printf ']}\n'
  } >&8
}

_detector_on_exit() {
  local rc=$?
  if [ "$_DS_PRINTED" -eq 0 ]; then
    detector_error "the scan ended early: exit $rc"
    _detector_print errored
    rc=2
  fi
  [ -z "$DETECTOR_DIR" ] || rm -rf "$DETECTOR_DIR"
  exit "$rc"
}

# detector_begin <check name> <category>
detector_begin() {
  _DS_NAME="$1"
  _DS_CATEGORY="$2"
  # A step that is interrupted has its output in a file; the check goes here.
  exec 8>&1
  trap _detector_on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  DETECTOR_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gaia-$1.XXXXXX")"
  : > "$DETECTOR_DIR/findings"
}

# detector_finish — print the check and end the scanner.
detector_finish() {
  if [ "$_DS_DUE" -ne "$_DS_PROVED" ]; then
    _detector_print errored
    exit 2
  fi
  if [ "$_DS_FINDINGS" -gt 0 ]; then
    _detector_print failed
  else
    _detector_print passed
  fi
  exit 0
}
