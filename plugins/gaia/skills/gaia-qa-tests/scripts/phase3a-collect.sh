#!/usr/bin/env bash
# phase3a-collect.sh — Phase 3A collector for the gaia-qa-tests skill.
#
# Invokes the AC-coverage analyzer, wraps its output in the
# analysis-results.json envelope, and writes the result to --output-dir.
# Errored conditions (unreadable story, analyzer failure, malformed output)
# produce an errored ac-coverage check so the resolver returns BLOCKED.
#
# --stack may be repeated; all values are forwarded to the analyzer.
# --print-stacks: put an errored result first, call the analyzer with
#   --print-stacks, print its stdout on success, exit 1 on failure.
# --undecided <path>: repeatable; the paths are written into the check's
#   undecided_test_files array (also when the check is errored).
#
# The analyzer output grows with the test tree, so it reaches jq through a
# file, never as a command-line argument. The result is written to a temporary
# file in the output directory and moved into place, and an errored result is
# put there first, so a run that dies leaves BLOCKED behind rather than an
# empty, partial or older file.
#
# Exit codes:
#   0 — success (analysis-results.json written, even if errored)
#   1 — caller error (missing/invalid required argument, or an output directory
#       that analysis-results.json cannot be written to), or --print-stacks
#       failure

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() {
  printf 'phase3a-collect.sh: %s\n' "$*" >&2
  exit 1
}

# --- Argument parsing ---
STORY_KEY=""
STORY_FILE=""
OUTPUT_DIR=""
TEST_DIR="."
MODEL="claude-opus-4-7"
_PRINT_STACKS=0
# Indexed arrays for --stack and --undecided. The analyzer alone judges
# the stack names. Never expand an empty array without the
# ${a[@]+"${a[@]}"} form under bash 3.2 set -u.
_stack_args=()
_undecided=()
_has_stack=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --story-key)
      [ "$#" -ge 2 ] || die "--story-key requires a value"
      STORY_KEY="$2"; shift 2 ;;
    --story-file)
      [ "$#" -ge 2 ] || die "--story-file requires a value"
      STORY_FILE="$2"; shift 2 ;;
    --output-dir)
      [ "$#" -ge 2 ] || die "--output-dir requires a value"
      OUTPUT_DIR="$2"; shift 2 ;;
    --test-dir)
      [ "$#" -ge 2 ] || die "--test-dir requires a value"
      TEST_DIR="$2"; shift 2 ;;
    --stack)
      [ "$#" -ge 2 ] || die "--stack requires a value"
      _stack_args+=(--stack "$2")
      _has_stack=1
      shift 2 ;;
    --model)
      [ "$#" -ge 2 ] || die "--model requires a value"
      MODEL="$2"; shift 2 ;;
    --print-stacks)
      _PRINT_STACKS=1; shift ;;
    --undecided)
      [ "$#" -ge 2 ] || die "--undecided requires a value"
      [ -n "$2" ] || die "--undecided requires a value"
      _undecided+=("=$2")
      shift 2 ;;
    *)
      die "unknown argument: $1" ;;
  esac
done

# --- Required-argument validation (exit 1) ---

[ -n "$STORY_KEY" ] || die "missing required --story-key"

if ! printf '%s' "$STORY_KEY" | grep -qE '^E[0-9]+-S[0-9]+$'; then
  die "malformed story key: $STORY_KEY (expected E<N>-S<N>)"
fi

[ -n "$STORY_FILE" ] || die "missing required --story-file"

[ -n "$OUTPUT_DIR" ] || die "missing required --output-dir"

[ -w "$OUTPUT_DIR" ] || die "--output-dir not writable: $OUTPUT_DIR"

if [ "$_PRINT_STACKS" -eq 0 ] && [ "$TEST_DIR" != "." ] && [ ! -d "$TEST_DIR" ]; then
  die "--test-dir not a directory: $TEST_DIR"
fi

RESULT="$OUTPUT_DIR/analysis-results.json"
[ ! -d "$RESULT" ] || die "analysis-results.json is a directory: $RESULT"

_result_tmp="$OUTPUT_DIR/.analysis-results.json.$$.tmp"

# --- Helpers: errored results ---

# Replace what cannot stand unescaped in a JSON string.
json_safe() {
  printf '%s' "$1" | tr '"\\' "'/" | tr '\000-\037\177' ' '
}

# put_errored <reason> — put an errored envelope in place. Undecided paths
# are passed through jq --args / $ARGS.positional so a path with a newline
# stays one entry. Each entry carries a leading = (added at parse time)
# stripped by the jq program, so a path starting with - is never eaten as
# an option. Falls back to a hand-written document when jq itself fails.
# Non-zero when the file cannot be written.
put_errored() {
  local reason="$1"
  jq -n \
    --arg sv "1.0" \
    --arg sk "$STORY_KEY" \
    --arg skill "gaia-qa-tests" \
    --arg model "$MODEL" \
    --arg reason "$reason" \
    '($ARGS.positional | map(.[1:]) | if length == 0 then null else . end) as $und
    | {
      schema_version: $sv,
      story_key: $sk,
      skill: $skill,
      model: $model,
      model_temperature: 0,
      checks: [
        ({
          name: "ac-coverage",
          status: "errored",
          error_reason: $reason,
          findings: []
        } + (if $und != null then {undecided_test_files: $und} else {} end))
      ]
    }' --args ${_undecided[@]+"${_undecided[@]}"} 2>/dev/null > "$_result_tmp" \
  || {
    # Fallback: hand-written JSON when jq itself fails.
    local _fb_und=""
    if [ "${#_undecided[@]}" -gt 0 ]; then
      _fb_und=',"undecided_test_files":['
      local _fb_first=1 _fb_p
      for _fb_p in "${_undecided[@]}"; do
        if [ "$_fb_first" -eq 1 ]; then _fb_first=0; else _fb_und="$_fb_und,"; fi
        _fb_und="$_fb_und\"$(json_safe "${_fb_p#=}")\""
      done
      _fb_und="$_fb_und]"
    fi
    printf '{"schema_version":"1.0","story_key":"%s","skill":"gaia-qa-tests","model":"%s","model_temperature":0,"checks":[{"name":"ac-coverage","status":"errored","error_reason":"%s","findings":[]%s}]}\n' \
      "$STORY_KEY" "$(json_safe "$MODEL")" "$(json_safe "$reason")" "$_fb_und" > "$_result_tmp"
  } \
  || return 1
  mv -f "$_result_tmp" "$RESULT"
}

# Always exits 0 so the caller can feed analysis-results.json to the resolver,
# which maps an errored check to BLOCKED. Exit 1 is reserved for caller errors
# (missing args) that should never occur once Phase 1 has validated inputs.
# If even this write fails, the errored result put in place at the start stays.
write_errored() {
  put_errored "$1" \
    || printf 'phase3a-collect.sh: could not record the cause in %s: %s\n' "$RESULT" "$1" >&2
  exit 0
}

# last_line <file> — the last non-blank line, shortened, for an error reason.
last_line() {
  grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -n 1 | cut -c1-300 || true
}

# --- Analyzer path and -x check (one place) ---

ANALYZER="$SCRIPT_DIR/ac-coverage-analyzer.sh"

# --- Work folder (one place) ---

_work_dir=""
trap 'rm -rf "${_work_dir:-}" "$_result_tmp"' EXIT

# From here on the output directory always holds an errored result until the
# finished one replaces it.
put_errored "collector did not finish" || die "cannot write $RESULT"

# --- --print-stacks mode ---

if [ "$_PRINT_STACKS" -eq 1 ]; then
  # Replace the initial errored result with a more descriptive one.
  put_errored "the collector was not started with the stacks of the story" \
    || die "cannot write $RESULT"

  if [ ! -x "$ANALYZER" ]; then
    printf 'phase3a-collect.sh: analyzer not executable: %s\n' "$ANALYZER" >&2
    put_errored "analyzer not executable: $ANALYZER" || true
    exit 1
  fi

  _work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ac-collect-XXXXXX")" \
    || { put_errored "could not create a temporary directory"; exit 1; }

  _ps_rc=0
  "$ANALYZER" --story-file "$STORY_FILE" --story-key "$STORY_KEY" \
    ${_stack_args[@]+"${_stack_args[@]}"} --print-stacks \
    > "$_work_dir/ps-stdout" 2> "$_work_dir/ps-stderr" || _ps_rc=$?

  if [ "$_ps_rc" -ne 0 ]; then
    _diag="$(last_line "$_work_dir/ps-stderr")"
    # Print the last diagnostic on our own stderr too.
    [ -z "$_diag" ] || printf '%s\n' "$_diag" >&2
    put_errored "analyzer --print-stacks exited with code $_ps_rc${_diag:+: $_diag}" || true
    exit 1
  fi

  # Success: print the analyzer's stdout and pass its stderr through
  # (carries notes such as "no File List section").
  cat "$_work_dir/ps-stdout"
  cat "$_work_dir/ps-stderr" >&2 2>/dev/null || true
  exit 0
fi

# --- Story file readability check ---

if [ ! -r "$STORY_FILE" ]; then
  write_errored "story file not readable: $STORY_FILE"
fi

# --- Run the analyzer (the analyzer alone judges the stack names) ---
# The analyzer's stderr never leaks into the collector's own stderr, and a
# failure carries the last diagnostic line into the errored check.

if [ ! -x "$ANALYZER" ]; then
  write_errored "analyzer not executable: $ANALYZER"
fi

# When no --stack was given, default to ts-dev (as today).
if [ "$_has_stack" -eq 0 ]; then
  _stack_args=(--stack ts-dev)
fi

_work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ac-collect-XXXXXX")" \
  || write_errored "could not create a temporary directory for the analyzer output"

analyzer_rc=0
"$ANALYZER" --story-file "$STORY_FILE" --story-key "$STORY_KEY" \
  ${_stack_args[@]+"${_stack_args[@]}"} --test-dir "$TEST_DIR" \
  > "$_work_dir/check.json" 2> "$_work_dir/stderr" || analyzer_rc=$?

if [ "$analyzer_rc" -ne 0 ]; then
  _diag="$(last_line "$_work_dir/stderr")"
  write_errored "analyzer exited with code $analyzer_rc${_diag:+: $_diag}"
fi

# The analyzer must print exactly one JSON object.
if ! jq -e -s 'length == 1 and (.[0] | type == "object")' \
  "$_work_dir/check.json" >/dev/null 2>&1; then
  write_errored "analyzer produced malformed JSON"
fi

# --- Build the envelope ---
# Add undecided_test_files in the SAME jq call that builds the envelope, so
# a path with a newline stays one entry (jq --args / $ARGS.positional).
# Each entry carries a leading = stripped by the jq program, so a path
# starting with - is never eaten as an option.

_jq_rc=0
jq -n \
  --arg sv "1.0" \
  --arg sk "$STORY_KEY" \
  --arg skill "gaia-qa-tests" \
  --arg model "$MODEL" \
  --slurpfile check "$_work_dir/check.json" \
  '($ARGS.positional | map(.[1:]) | if length == 0 then null else . end) as $und
  | ($check[0] + (if $und != null then {undecided_test_files: $und} else {} end)) as $ck
  | {
    schema_version: $sv,
    story_key: $sk,
    skill: $skill,
    model: $model,
    model_temperature: 0,
    checks: [$ck]
  }' --args ${_undecided[@]+"${_undecided[@]}"} \
  2>"$_work_dir/stderr" > "$_result_tmp" || _jq_rc=$?

if [ "$_jq_rc" -ne 0 ]; then
  _diag="$(last_line "$_work_dir/stderr")"
  write_errored "could not build the result envelope (exit $_jq_rc)${_diag:+: $_diag}"
fi

mv -f "$_result_tmp" "$RESULT" 2>/dev/null \
  || write_errored "could not move the finished result into place"

exit 0
