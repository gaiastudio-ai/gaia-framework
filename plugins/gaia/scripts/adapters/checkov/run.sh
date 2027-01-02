#!/usr/bin/env bash
# adapters/checkov/run.sh — adapter contract for Checkov.
#
# Contract: run --input <file-list> --config <adapter-config> --output <fragment.json>
#               --runtime-profile {subprocess|container|network} --timeout {seconds}
#
# checkov is not supported in this version. The adapter starts nothing, neither
# the tool nor a container, and ends as a failed scan, so a project that has
# checkov configured is told and never gets a clean result. Without files there
# is nothing to scan, and the result is "not applicable" as with every adapter.
#
# Exit codes:
#   0   — no files in the file list
#   1   — everything else: checkov is not supported

set -euo pipefail
LC_ALL=C
export LC_ALL

INPUT=""
OUTPUT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --input) INPUT="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    # Part of the contract, without a meaning here.
    --config|--runtime-profile|--timeout) shift 2 ;;
    -h|--help)
      cat <<EOF
adapters/checkov/run.sh — contract entry for Checkov (not supported in this version).
Usage:
  run.sh --input <file-list> [--config <path>] [--output <path>]
         [--runtime-profile subprocess|container|network] [--timeout <seconds>]
EOF
      exit 0 ;;
    *) echo "run.sh: unknown arg: $1" >&2; exit 1 ;;
  esac
done

# Shared check: hands the reason of a failed scan to the evidence.
_check_lib="$(cd "$(dirname "$0")" && pwd)/../../lib/scanner-report-check.sh"
[ -r "$_check_lib" ] || _check_lib="${GAIA_SCANNER_REPORT_LIB:-}"
[ -r "$_check_lib" ] || { echo "run.sh: scanner-report-check.sh not found" >&2; exit 1; }
# shellcheck source=SCRIPTDIR/../../lib/scanner-report-check.sh
. "$_check_lib"

[ -n "$INPUT" ] || { echo "run.sh: --input required" >&2; exit 1; }
[ -r "$INPUT" ] || { echo "run.sh: input file not readable: $INPUT" >&2; exit 1; }

exit_rc=1
detail="checkov is not supported in this version, nothing was scanned"
if ! grep -q . "$INPUT"; then
  exit_rc=0
  fragment='{"name":"checkov","status":"not_applicable","reason":"no files in file list","findings":[]}'
else
  echo "run.sh: checkov: $detail" >&2
  scanner_record null "$detail"
  fragment="$(jq -nc --arg err "$detail" '{name:"checkov",status:"errored",findings:[],raw:"",error_detail:$err}')"
fi

if [ -n "$OUTPUT" ]; then
  printf '%s\n' "$fragment" > "$OUTPUT"
else
  printf '%s\n' "$fragment"
fi

exit "$exit_rc"
