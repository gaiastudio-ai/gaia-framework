#!/usr/bin/env bash
# adapters/semgrep/run.sh — adapter contract for Semgrep.
#
# Contract: run --input <file-list> --config <adapter-config> --output <fragment.json>
#               --runtime-profile {subprocess|container|network} --timeout {seconds}
#
# Invokes semgrep --json against the file list (natively or through the
# docker runner) and emits a deterministic analysis-results fragment.
# Exit code 0 = ran cleanly, 1 = scanner errored. The probe interprets
# exit-code semantics.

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
adapters/semgrep/run.sh — contract entry for Semgrep.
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

# Read targets from the file-list line by line (bash 3.2-compat).
TARGETS=()
while IFS= read -r _line || [ -n "$_line" ]; do
  [ -z "$_line" ] || TARGETS+=("$_line")
done < "$INPUT"

_run_native() {
  if ! command -v semgrep >/dev/null 2>&1; then
    echo "semgrep not found on PATH" >&2
    return 127
  fi
  local args=(--json --quiet --metrics=off)
  if [ -n "$CONFIG" ]; then
    args+=(--config "$CONFIG")
  else
    args+=(--config "p/default")
  fi
  # Load regression-rule library rule.yml files as extra configs.
  if [ -n "${SEMGREP_EXTRA_RULE_CONFIGS:-}" ]; then
    local IFS=':'
    local _extra_cfg
    for _extra_cfg in $SEMGREP_EXTRA_RULE_CONFIGS; do
      [ -f "$_extra_cfg" ] && args+=(--config "$_extra_cfg")
    done
  fi
  # Exclude library test fixtures from scanning (they contain must-fire
  # patterns that would produce false findings on the framework itself).
  args+=(--exclude "plugins/gaia/scripts/lint-rules/*/test/*")
  semgrep "${args[@]}" -- "${TARGETS[@]}"
}

_run_docker() {
  local image="${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}"
  if [ -z "$CONFIG" ]; then
    # Semgrep rules are not baked into the image (moved to a separate story).
    # Without baked rules, docker mode with --network=none cannot fetch from
    # the registry and must not do an empty pass. Fail explicitly.
    echo "semgrep rules are not baked into the image; docker mode requires baked rules or an explicit --config path" >&2
    return 1
  fi
  local args=(semgrep --json --quiet --metrics=off --config "$CONFIG")
  local docker_targets=()
  for t in "${TARGETS[@]}"; do
    docker_targets+=("/workspace/$t")
  done
  local code_root; code_root="$(pwd)"
  docker run --rm --network=none \
    -v "${code_root}:/workspace:ro" \
    "$image" "${args[@]}" -- "${docker_targets[@]}"
}

REPORT_TMP="$(mktemp -t semgrep-report-XXXXXX)"
ERR_TMP="$(mktemp -t semgrep-err-XXXXXX)"
trap 'rm -f "$REPORT_TMP" "$ERR_TMP" 2>/dev/null || true' EXIT

rc=0
case "$RUNTIME_PROFILE" in
  container) _run_docker > "$REPORT_TMP" 2> "$ERR_TMP" || rc=$? ;;
  *)         _run_native > "$REPORT_TMP" 2> "$ERR_TMP" || rc=$? ;;
esac
# Exit 0 without a valid report is a failed scan, not a clean one.
scanner_judge semgrep "$rc" "$REPORT_TMP" || true
problem="$SCANNER_PROBLEM"
raw="$(cat "$REPORT_TMP")"

to_map="$raw"
[ "$SCANNER_NO_REPORT" = "false" ] || to_map=""

# Map semgrep JSON into findings[].
# semgrep --json exits 0 with findings present; the results object is
# {"results": [...], "errors": [...]}.
# In the container the project lies in /workspace. Elsewhere a path that starts
# so belongs to another folder and stays as it is.
scan_root=""
[ "$RUNTIME_PROFILE" != "container" ] || scan_root="/workspace/"
findings="$(printf '%s' "$to_map" | jq -c --arg root "$scan_root" '
  [(.results // [])[] | {
    id: (.check_id // "unknown"),
    severity: (if (.extra.severity // "WARNING") == "ERROR" then "high"
               elif (.extra.severity // "WARNING") == "WARNING" then "medium"
               else "low" end),
    message: ((.check_id // "finding") + ": " + (.extra.message // "issue detected") +
              " at " + ((.path // "unknown") | ltrimstr($root)) + ":" + ((.start.line // 0) | tostring)),
    path: ((.path // "") | ltrimstr($root)),
    line: (.start.line // null),
    end_line: (.end.line // .start.line // null),
    source: "semgrep"
  }]
' 2>/dev/null)" || findings=""
if [ -z "$findings" ]; then
  findings="[]"
  [ -n "$problem" ] || problem="exit $rc, the findings in the report cannot be read"
fi

detail=""
exit_rc=0
if [ -n "$problem" ]; then
  # With --quiet semgrep leaves its reasons in the report only.
  if [ -z "$(scanner_error_tail "$ERR_TMP")" ]; then
    jq -r '.errors[]? | .message? // .long_msg? // .type? // empty | tostring' \
      "$REPORT_TMP" > "$ERR_TMP" 2>/dev/null || true
  fi
  detail="$(scanner_detail "$problem" "$ERR_TMP")"
  exit_rc="$rc"
  [ "$exit_rc" -ne 0 ] || exit_rc=1
  echo "run.sh: semgrep: $detail" >&2
fi
scanner_record "$rc" "$detail"

fragment="$(scanner_jq -nc \
  --arg name "semgrep" \
  --argjson findings "$findings" \
  --arg raw "$raw" \
  --argjson rc "$exit_rc" \
  --arg err "$detail" \
  '{name: $name, status: (if $rc == 0 then "passed" else "errored" end), findings: $findings, raw: $raw}
   + (if $err == "" then {} else {error_detail: $err} end)')"

if [ -n "$OUTPUT" ]; then
  printf '%s\n' "$fragment" > "$OUTPUT"
else
  printf '%s\n' "$fragment"
fi

exit "$exit_rc"
