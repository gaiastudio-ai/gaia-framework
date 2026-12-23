#!/usr/bin/env bash
# phase3a-collect.sh — Phase 3A collector for the gaia-qa-tests skill.
#
# Invokes the AC-coverage analyzer, wraps its output in the
# analysis-results.json envelope, and writes the result to --output-dir.
# Errored conditions (unreadable story, analyzer failure, malformed output)
# produce an errored ac-coverage check so the resolver returns BLOCKED.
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
#       that analysis-results.json cannot be written to)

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
STACK="ts-dev"
MODEL="claude-opus-4-7"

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
      STACK="$2"; shift 2 ;;
    --model)
      [ "$#" -ge 2 ] || die "--model requires a value"
      MODEL="$2"; shift 2 ;;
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

if [ "$TEST_DIR" != "." ] && [ ! -d "$TEST_DIR" ]; then
  die "--test-dir not a directory: $TEST_DIR"
fi

RESULT="$OUTPUT_DIR/analysis-results.json"
[ ! -d "$RESULT" ] || die "analysis-results.json is a directory: $RESULT"

_result_tmp="$OUTPUT_DIR/.analysis-results.json.$$.tmp"
_work_dir=""
trap 'rm -rf "${_work_dir:-}" "$_result_tmp"' EXIT

# --- Helpers: errored results ---

# Replace what cannot stand unescaped in a JSON string.
json_safe() {
  printf '%s' "$1" | tr '"\\' "'/" | tr '\000-\037\177' ' '
}

# put_errored <reason> — put an errored envelope in place. Falls back to a
# hand-written document when jq itself is what fails. Non-zero when the file
# cannot be written.
put_errored() {
  local reason="$1"
  jq -n \
    --arg sv "1.0" \
    --arg sk "$STORY_KEY" \
    --arg skill "gaia-qa-tests" \
    --arg model "$MODEL" \
    --arg reason "$reason" \
    '{
      schema_version: $sv,
      story_key: $sk,
      skill: $skill,
      model: $model,
      model_temperature: 0,
      checks: [
        {
          name: "ac-coverage",
          status: "errored",
          error_reason: $reason,
          findings: []
        }
      ]
    }' 2>/dev/null > "$_result_tmp" \
  || printf '{"schema_version":"1.0","story_key":"%s","skill":"gaia-qa-tests","model":"%s","model_temperature":0,"checks":[{"name":"ac-coverage","status":"errored","error_reason":"%s","findings":[]}]}\n' \
    "$STORY_KEY" "$(json_safe "$MODEL")" "$(json_safe "$reason")" > "$_result_tmp" \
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

# From here on the output directory always holds an errored result until the
# finished one replaces it.
put_errored "collector did not finish" || die "cannot write $RESULT"

# --- Story file readability check ---

if [ ! -r "$STORY_FILE" ]; then
  write_errored "story file not readable: $STORY_FILE"
fi

# --- Run the analyzer ---

ANALYZER="$SCRIPT_DIR/ac-coverage-analyzer.sh"

if [ ! -x "$ANALYZER" ]; then
  write_errored "analyzer not executable: $ANALYZER"
fi

# Capture the analyzer output and diagnostics in private files. Its stderr
# never leaks into the collector's own stderr, and a failure carries the last
# diagnostic line into the errored check.
_work_dir="$(mktemp -d "${TMPDIR:-/tmp}/ac-collect-XXXXXX")" \
  || write_errored "could not create a temporary directory for the analyzer output"
analyzer_rc=0
"$ANALYZER" \
  --story-file "$STORY_FILE" \
  --story-key "$STORY_KEY" \
  --test-dir "$TEST_DIR" \
  --stack "$STACK" >"$_work_dir/check.json" 2>"$_work_dir/stderr" || analyzer_rc=$?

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

_jq_rc=0
jq -n \
  --arg sv "1.0" \
  --arg sk "$STORY_KEY" \
  --arg skill "gaia-qa-tests" \
  --arg model "$MODEL" \
  --slurpfile check "$_work_dir/check.json" \
  '{
    schema_version: $sv,
    story_key: $sk,
    skill: $skill,
    model: $model,
    model_temperature: 0,
    checks: $check
  }' 2>"$_work_dir/stderr" > "$_result_tmp" || _jq_rc=$?

if [ "$_jq_rc" -ne 0 ]; then
  _diag="$(last_line "$_work_dir/stderr")"
  write_errored "could not build the result envelope (exit $_jq_rc)${_diag:+: $_diag}"
fi

mv -f "$_result_tmp" "$RESULT" 2>/dev/null \
  || write_errored "could not move the finished result into place"

exit 0
