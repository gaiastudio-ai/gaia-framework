#!/usr/bin/env bash
# adapters/gitleaks/run.sh — adapter contract for Gitleaks.
#
# Contract: run --input <file-list> --config <adapter-config> --output <fragment.json>
#               --runtime-profile {subprocess|container|network} --timeout {seconds}
#
# Runs gitleaks with redaction enabled against the listed files and maps its
# JSON output into a deterministic analysis-results fragment. When gitleaks
# exits 1 with a report (leaks found), the adapter maps each leak to a finding
# rather than treating it as an error.
#
# Exit codes:
#   0   — scan completed (findings may be present)
#   1   — scanner infrastructure error (NOT "leaks found" — that is exit 0)
#   127 — gitleaks not found on PATH

set -euo pipefail
LC_ALL=C
export LC_ALL

INPUT=""
CONFIG=""
OUTPUT=""
RUNTIME_PROFILE="subprocess"
TIMEOUT=180

while [ "$#" -gt 0 ]; do
  case "$1" in
    --input) INPUT="$2"; shift 2 ;;
    --config) CONFIG="$2"; shift 2 ;;
    --output) OUTPUT="$2"; shift 2 ;;
    --runtime-profile) RUNTIME_PROFILE="$2"; shift 2 ;;
    --timeout) TIMEOUT="$2"; shift 2 ;;
    -h|--help)
      cat <<EOF
adapters/gitleaks/run.sh — contract entry for Gitleaks.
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

# Build the scan directory from the file list. Gitleaks scans directories,
# so we create a temporary directory with the listed files and scan that.
# This respects the --input contract: only listed files are scanned.
# In container mode, files are copied (symlinks dangle inside the container).
# In native mode, files are symlinked for efficiency.
SCAN_TMP="$(mktemp -d -t gitleaks-scan-XXXXXX)"
# gitleaks reports clean paths. TMPDIR can hold a double slash or a link, and
# then the folder would not be found in them.
SCAN_TMP="$(cd -- "$SCAN_TMP" && pwd -P)"
REPORT_TMP="$(mktemp -t gitleaks-report-XXXXXX.json)"
ERR_TMP="$(mktemp -t gitleaks-err-XXXXXX)"
_cleanup() { rm -rf "${SCAN_TMP:?}" "${REPORT_TMP:?}" "${ERR_TMP:?}" 2>/dev/null || true; }
trap _cleanup EXIT

_use_copy="false"
[ "$RUNTIME_PROFILE" = "container" ] && _use_copy="true"

file_count=0
while IFS= read -r _line || [ -n "$_line" ]; do
  [ -n "$_line" ] || continue
  if [ -f "$_line" ]; then
    # Use parameter expansion instead of dirname/basename to avoid
    # treating leading-dash filenames as options.
    case "$_line" in
      */*) _dir_part="${_line%/*}"; _base_part="${_line##*/}" ;;
      *)   _dir_part="."; _base_part="$_line" ;;
    esac
    _parent="$SCAN_TMP/$_dir_part"
    mkdir -p "$_parent" 2>/dev/null || true
    if [ "$_use_copy" = "true" ]; then
      cp -- "$_line" "$SCAN_TMP/$_line" 2>/dev/null || continue
    else
      # Resolve the source to an absolute path for the symlink target.
      _abs_dir="$(cd -- "$_dir_part" 2>/dev/null && pwd)" || continue
      ln -sf "${_abs_dir}/${_base_part}" "$SCAN_TMP/$_line" 2>/dev/null || true
    fi
    file_count=$((file_count + 1))
  fi
done < "$INPUT"

# gitleaks writes its report to a file. It exits 1 when it found leaks, but
# also when it could not run, so the exit code alone says nothing.
_run_native() {
  if ! command -v gitleaks >/dev/null 2>&1; then
    echo "gitleaks not found on PATH" >&2
    return 127
  fi
  local args=(detect --no-git --redact --follow-symlinks --report-format json --report-path "$REPORT_TMP" --source "$SCAN_TMP")
  if [ -n "$CONFIG" ]; then
    args+=(--config "$CONFIG")
  fi
  gitleaks "${args[@]}"
}

_run_docker() {
  local image="${GAIA_TOOLS_IMAGE:-ghcr.io/gaiastudio-ai/gaia-tools:latest}"
  local gl_rc=0
  local args=(gitleaks detect --no-git --redact --follow-symlinks --report-format json --report-path /out/report.json --source /workspace)
  if [ -n "$CONFIG" ]; then
    args+=(--config "$CONFIG")
  fi
  local out_tmp; out_tmp="$(mktemp -d -t gitleaks-docker-out-XXXXXX)"
  docker run --rm --network=none \
    -v "${SCAN_TMP}:/workspace:ro" \
    -v "${out_tmp}:/out" \
    "$image" "${args[@]}" || gl_rc=$?
  if [ -f "$out_tmp/report.json" ]; then
    cat "$out_tmp/report.json" > "$REPORT_TMP"
  fi
  rm -rf "${out_tmp:?}"
  return "$gl_rc"
}

rc=0
case "$RUNTIME_PROFILE" in
  container) _run_docker >/dev/null 2> "$ERR_TMP" || rc=$? ;;
  *)         _run_native >/dev/null 2> "$ERR_TMP" || rc=$? ;;
esac
scanner_judge gitleaks "$rc" "$REPORT_TMP" || true
problem="$SCANNER_PROBLEM"
raw="$(cat "$REPORT_TMP")"

to_map="$raw"
[ "$SCANNER_NO_REPORT" = "false" ] || to_map=""

# Map gitleaks JSON into findings[]. The message names the file as it was
# listed, without the scan folder, whose name is new in every scan. Only the
# folder of this scan is cut off: a project folder can have a name like it, and
# two files must not get one name.
# Limit: the secret itself is hidden, but a file name is written as it is, also
# when it holds a secret.
scan_root="$SCAN_TMP"
[ "$RUNTIME_PROFILE" != "container" ] || scan_root="/workspace"
findings="$(printf '%s' "$to_map" | jq -c --arg root "$scan_root/" '
  if type == "array" then
    [.[] | {
      id: (.RuleID // "unknown"),
      severity: "high",
      message: ((.RuleID // "leak") + " in "
                + ([.SymlinkFile, .File, "unknown" | select(. != null and . != "")] | first
                   | ltrimstr($root))
                + (if (.StartLine | type) == "number" then ":\(.StartLine)" else "" end)
                + " (redacted)"),
      source: "gitleaks"
    }]
  else []
  end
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
  echo "run.sh: gitleaks: $detail" >&2
fi
scanner_record "$rc" "$detail"

fragment="$(scanner_jq -nc \
  --arg name "gitleaks" \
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
