#!/usr/bin/env bash
# phase3a-collect.sh — gaia-test-e2e Phase 3A evidence collection.
#
# Deterministic shell driver that:
#   1. Probes adapter availability via tool-availability-probe.sh
#   2. If `available`, invokes the adapter's run.sh to execute the e2e suite,
#      capturing stdout/stderr to {output-dir}/evidence/.
#   3. Parses the adapter fragment into a top-level analysis-results.json
#      conforming to plugins/gaia/schemas/analysis-results.schema.json.
#   4. If probe returned `expected_and_missing` or `ran_and_errored`, emits an
#      analysis-results.json whose checks[0].status is `errored` with
#      error_reason populated — verdict-resolver.sh then maps to BLOCKED.
#
# Contract:
#   phase3a-collect.sh --adapter-dir <path> --output-dir <path>
#                      [--story-key <key>] [--target-url <url>]
#                      [--config <path>] [--timeout <seconds>]
#
# Exit codes:
#   0  evidence collected (irrespective of probe outcome — the analysis-results
#      file always exists after successful invocation; consumers read the
#      checks[].status to decide the verdict).
#   1  caller error (missing required flag, no adapter dir, etc.)
#
# POSIX discipline: bash 3.2 / macOS-compatible, set -euo pipefail, LC_ALL=C.

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="gaia-test-e2e/phase3a-collect.sh"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
PROBE="$PLUGIN_ROOT/scripts/tool-availability-probe.sh"

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die() { log "$*"; exit 1; }

ADAPTER_DIR=""
OUTPUT_DIR=""
STORY_KEY=""
TARGET_URL=""
CONFIG=""
TIMEOUT=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --adapter-dir) ADAPTER_DIR="$2"; shift 2 ;;
    --output-dir)  OUTPUT_DIR="$2"; shift 2 ;;
    --story-key)   STORY_KEY="$2"; shift 2 ;;
    --target-url)  TARGET_URL="$2"; shift 2 ;;
    --config)      CONFIG="$2"; shift 2 ;;
    --timeout)     TIMEOUT="$2"; shift 2 ;;
    -h|--help)
      cat <<EOF
$SCRIPT_NAME — Phase 3A evidence collection for /gaia-test-e2e.
Usage:
  phase3a-collect.sh --adapter-dir <path> --output-dir <path>
                     [--story-key <key>] [--target-url <url>]
                     [--config <path>] [--timeout <seconds>]
EOF
      exit 0 ;;
    *) die "unknown arg: $1" ;;
  esac
done

[ -n "$ADAPTER_DIR" ] || die "--adapter-dir required"
[ -n "$OUTPUT_DIR" ]  || die "--output-dir required"
[ -d "$ADAPTER_DIR" ] || die "adapter dir not found: $ADAPTER_DIR"
[ -f "$ADAPTER_DIR/adapter.json" ] || die "adapter.json missing in $ADAPTER_DIR"
[ -x "$ADAPTER_DIR/run.sh" ] || die "run.sh missing or not executable in $ADAPTER_DIR"
[ -x "$PROBE" ] || die "tool-availability-probe.sh not found at $PROBE"

mkdir -p "$OUTPUT_DIR/evidence"

ADAPTER_NAME="$(basename "$ADAPTER_DIR")"

# Build a synthetic single-entry file-list. E2E adapters are project-scope
# (file-extensions: []), so the probe only requires a non-empty file-list to
# avoid the not_applicable short-circuit.
FILE_LIST="$OUTPUT_DIR/evidence/file-list.txt"
printf 'e2e-suite\n' > "$FILE_LIST"

# 1. Probe.
PROBE_ARGS=(--adapter-dir "$ADAPTER_DIR" --file-list "$FILE_LIST")
if [ -n "$TIMEOUT" ]; then
  PROBE_ARGS+=(--timeout "$TIMEOUT")
fi
if [ -n "$CONFIG" ]; then
  PROBE_ARGS+=(--config "$CONFIG")
fi

probe_rc=0
probe_out="$("$PROBE" "${PROBE_ARGS[@]}" 2>"$OUTPUT_DIR/evidence/probe.stderr")" || probe_rc=$?

probe_state="$(printf '%s' "$probe_out" | jq -r '.state // "unknown"')"
probe_err="$(printf '%s' "$probe_out" | jq -r '.error_detail // ""')"
printf '%s\n' "$probe_out" > "$OUTPUT_DIR/evidence/probe.json"

# 2. Map probe state to check.status.
case "$probe_state" in
  available)
    check_status="passed"
    error_reason=""
    ;;
  not_applicable)
    check_status="skipped"
    error_reason="probe returned not_applicable (file-list empty for project-scope adapter)"
    ;;
  expected_and_missing)
    check_status="errored"
    error_reason="adapter provider not on PATH ($probe_err) — install the underlying tool to enable this adapter"
    ;;
  ran_and_errored)
    check_status="errored"
    error_reason="adapter run.sh failed: $probe_err"
    ;;
  *)
    check_status="errored"
    error_reason="probe returned unknown state: $probe_state"
    ;;
esac

# 3. If `available`, also invoke run.sh to harvest the analysis-results
# fragment. The probe already exercised run.sh once during the available
# check, but its output is not surfaced — so we re-invoke for evidence.
if [ "$check_status" = "passed" ]; then
  run_rc=0
  run_args=(--input "$FILE_LIST" --output "$OUTPUT_DIR/evidence/${ADAPTER_NAME}-fragment.json")
  if [ -n "$CONFIG" ]; then
    run_args+=(--config "$CONFIG")
  fi
  if [ -n "$TARGET_URL" ]; then
    run_args+=(--target-url "$TARGET_URL")
  fi
  if [ -n "$TIMEOUT" ]; then
    run_args+=(--timeout "$TIMEOUT")
  fi
  "$ADAPTER_DIR/run.sh" "${run_args[@]}" \
    >"$OUTPUT_DIR/evidence/${ADAPTER_NAME}.stdout" \
    2>"$OUTPUT_DIR/evidence/${ADAPTER_NAME}.stderr" || run_rc=$?

  # If run.sh failed despite the probe saying available, downgrade to errored.
  if [ "$run_rc" -ne 0 ]; then
    check_status="errored"
    error_reason="adapter run.sh exited $run_rc despite probe=available"
  fi
fi

# 3b. Read the adapter's result fragment. A zero exit is not a result: the
# fragment must be a JSON object with status "passed" or "failed" and a
# findings array whose entries carry the canonical finding fields. Per the
# adapter run contract, blocking findings mean "failed" (REQUEST_CHANGES),
# and "failed" needs at least one blocking finding. A missing, empty,
# malformed or status-less fragment, or status "errored", is an errored
# check (BLOCKED). Findings on a passing fragment are kept.
fragment_findings="[]"
if [ "$check_status" = "passed" ]; then
  fragment_file="$OUTPUT_DIR/evidence/${ADAPTER_NAME}-fragment.json"
  if [ ! -s "$fragment_file" ]; then
    check_status="errored"
    error_reason="adapter exited 0 but wrote no result fragment"
  elif frag_eval="$(jq -c '
      def finding_ok:
        type == "object"
        and (.severity | type) == "string" and (.rule | type) == "string"
        and (.message | type) == "string" and (.blocking | type) == "boolean"
        and ((has("file") | not) or .file == null or (.file | type) == "string")
        and ((has("line") | not) or .line == null
             or ((.line | type) == "number" and .line >= 0 and .line == (.line | floor)));
      if type != "object" then error("the fragment is not a JSON object")
      elif (.status | type) != "string" then error("the fragment has no status")
      elif (.findings | type) != "array" then error("the fragment has no findings array")
      elif ([.findings[] | select(finding_ok | not)] | length) > 0
        then error("the fragment has a finding without the canonical fields")
      else . end
      | ([.findings[] | select(.blocking)] | length) as $blocking
      | if .status == "passed" then
          {status: (if $blocking > 0 then "failed" else "passed" end), findings: .findings}
        elif .status == "failed" then
          if $blocking > 0 then {status: "failed", findings: .findings}
          else error("the fragment reports failed with no blocking finding") end
        elif .status == "errored" then error("the adapter reports status errored")
        else error("the fragment reports unknown status \(.status | tojson)") end
    ' "$fragment_file" 2>&1)"; then
    check_status="$(jq -r '.status' <<<"$frag_eval")"
    fragment_findings="$(jq -c '.findings' <<<"$frag_eval")"
  else
    check_status="errored"
    error_reason="adapter result fragment rejected: ${frag_eval#jq: error (at *): }"
  fi
fi

# 4. Compose top-level analysis-results.json.
SCHEMA_VERSION="1.0"
SKILL_NAME="gaia-test-e2e"
MODEL="${E2E_MODEL:-claude-opus-4-7}"
MODEL_TEMP="${E2E_MODEL_TEMP:-0}"

# Resolve story_key — fall back to canonical placeholder if not passed (the
# top-level schema requires the field but the deployment-phase action skill
# is sometimes invoked outside the story-key context).
sk="${STORY_KEY:-E0-S0}"

# Build the check object.
if [ "$check_status" = "passed" ]; then
  check_obj="$(jq -nc \
    --arg name "$ADAPTER_NAME" \
    --arg status "$check_status" \
    --argjson findings "$fragment_findings" \
    '{name: $name, scope: "project", status: $status, findings: $findings}')"
elif [ "$check_status" = "failed" ]; then
  check_obj="$(jq -nc \
    --arg name "$ADAPTER_NAME" \
    --argjson findings "$fragment_findings" \
    '{name: $name, scope: "project", status: "failed", findings: $findings}')"
elif [ "$check_status" = "skipped" ]; then
  check_obj="$(jq -nc \
    --arg name "$ADAPTER_NAME" \
    --arg status "$check_status" \
    --arg reason "$error_reason" \
    '{name: $name, scope: "project", status: $status, skip_reason: $reason, findings: []}')"
else
  check_obj="$(jq -nc \
    --arg name "$ADAPTER_NAME" \
    --arg status "$check_status" \
    --arg reason "$error_reason" \
    '{name: $name, scope: "project", status: $status, error_reason: $reason, findings: []}')"
fi

jq -n \
  --arg sv "$SCHEMA_VERSION" \
  --arg sk "$sk" \
  --arg sn "$SKILL_NAME" \
  --arg model "$MODEL" \
  --argjson temp "$MODEL_TEMP" \
  --argjson check "$check_obj" \
  '{schema_version: $sv, story_key: $sk, skill: $sn, model: $model, model_temperature: $temp, checks: [$check]}' \
  > "$OUTPUT_DIR/analysis-results.json"

log "phase3a complete: adapter=$ADAPTER_NAME state=$probe_state status=$check_status"
exit 0
