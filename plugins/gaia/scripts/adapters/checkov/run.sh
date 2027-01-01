#!/usr/bin/env bash
# adapters/checkov/run.sh — adapter contract for Checkov.
#
# Contract: run --input <file-list> --config <adapter-config> --output <fragment.json>
#               --runtime-profile {subprocess|container|network} --timeout {seconds}
#
# Runs checkov in soft-fail mode against the files in the list and maps
# its JSON output into a deterministic analysis-results fragment.
#
# Exit codes:
#   0   — scan completed (findings may be present; soft-fail mode)
#   1   — scanner errored (infrastructure failure, not "checks failed")
#   127 — checkov not found on PATH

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
adapters/checkov/run.sh — contract entry for Checkov.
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

# Read targets from the file-list line by line (bash 3.2 compat).
TARGETS=()
while IFS= read -r _line || [ -n "$_line" ]; do
  [ -z "$_line" ] || TARGETS+=("$_line")
done < "$INPUT"

if [ "${#TARGETS[@]}" -eq 0 ]; then
  fragment="$(jq -nc '{name:"checkov",status:"not_applicable",reason:"no files in file list",findings:[]}')"
  if [ -n "$OUTPUT" ]; then printf '%s\n' "$fragment" > "$OUTPUT"; else printf '%s\n' "$fragment"; fi
  exit 0
fi

_run_native() {
  if ! command -v checkov >/dev/null 2>&1; then
    echo "checkov not found on PATH" >&2
    return 127
  fi
  local args=(--soft-fail --output json --download-external-modules false)
  for t in "${TARGETS[@]}"; do
    args+=(-f "$t")
  done
  checkov "${args[@]}"
}

_run_docker() {
  local image="${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}"
  local args=(checkov --soft-fail --output json --download-external-modules false)
  for t in "${TARGETS[@]}"; do
    args+=(-f "/workspace/$t")
  done
  local code_root; code_root="$(pwd)"
  docker run --rm --network=none \
    -v "${code_root}:/workspace:ro" \
    "$image" "${args[@]}"
}

REPORT_TMP="$(mktemp -t checkov-report-XXXXXX)"
ERR_TMP="$(mktemp -t checkov-err-XXXXXX)"
trap 'rm -f "$REPORT_TMP" "$ERR_TMP" 2>/dev/null || true' EXIT

rc=0
case "$RUNTIME_PROFILE" in
  container) _run_docker > "$REPORT_TMP" 2> "$ERR_TMP" || rc=$? ;;
  *)         _run_native > "$REPORT_TMP" 2> "$ERR_TMP" || rc=$? ;;
esac
# Exit 0 without a valid report is a failed scan, not a clean one.
scanner_judge checkov "$rc" "$REPORT_TMP" || true
problem="$SCANNER_PROBLEM"
raw="$(cat "$REPORT_TMP")"

to_map="$raw"
[ "$SCANNER_NO_REPORT" = "false" ] || to_map=""

# Map checkov JSON into findings[]. file_path is relative to the folder that all
# checked files share, so it can leave out folders; repo_file_path holds them,
# seen from the folder checkov was started in. That folder is not known in the
# container, so there the full path counts, without /workspace, where the project
# lies. Two resources can start in one line, so the resource is named too.
scan_root=""
[ "$RUNTIME_PROFILE" != "container" ] || scan_root="/workspace/"
findings="$(printf '%s' "$to_map" | jq -c --arg root "$scan_root" '
  def map_sev: if . == "CRITICAL" then "critical"
               elif . == "HIGH" then "high"
               elif . == "MEDIUM" then "medium"
               else "low" end;
  [
    (if type == "array" then .[] else . end) |
    (.results.failed_checks // [])[] |
    {
      id: (.check_id // "unknown"),
      severity: ((.severity // "MEDIUM") | map_sev),
      message: (.check_id + ": " + ([.check_name, .name, "check failed" | select(type == "string" and . != "")] | first) + " in "
                + (if $root != "" and (.file_abs_path | type) == "string" and (.file_abs_path | startswith($root))
                   then "/" + (.file_abs_path | ltrimstr($root))
                   else [.repo_file_path, .file_path, "unknown" | select(type == "string" and . != "")] | first end)
                + (if (.file_line_range | type) == "array" and (.file_line_range[0] | type) == "number"
                   then ":\(.file_line_range[0])" else "" end)
                + (if (.resource | type) == "string" and .resource != "" then " (\(.resource))" else "" end)),
      source: "checkov"
    }
  ]
' 2>/dev/null)" || findings=""
if [ -z "$findings" ]; then
  findings="[]"
  [ -n "$problem" ] || problem="exit $rc, the findings in the report cannot be read"
fi

detail=""
exit_rc=0
if [ -n "$problem" ]; then
  detail="$(scanner_detail "$problem" "$ERR_TMP")"
  exit_rc="$rc"
  [ "$exit_rc" -ne 0 ] || exit_rc=1
  echo "run.sh: checkov: $detail" >&2
fi
scanner_record "$rc" "$detail"

fragment="$(scanner_jq -nc \
  --arg name "checkov" \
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
