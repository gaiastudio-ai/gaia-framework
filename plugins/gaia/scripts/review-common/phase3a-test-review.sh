#!/usr/bin/env bash
# phase3a-test-review.sh — Phase 3A toolkit driver for /gaia-review-test.
#
# Purpose
# -------
# Sequence the four deterministic Phase 3A scanners for the test-review skill —
# `smell-detector`, `flakiness-analyzer`,
# `fixture-analyzer`, `tag-conformance-detector` — and merge their per-script
# `checks[]` fragments into a single canonical `analysis-results.json`
# document validating against `plugins/gaia/schemas/analysis-results.schema.json`
# (`schema_version: "1.0"`).
#
# Output (stdout): a complete `analysis-results.json` document. Exit 0 on
# successful run (regardless of whether findings exist). Exit 1 on caller
# error (missing --story-key, missing --stack, missing input target).
#
# The document always has the checks of all scanners. An errored check is taken
# over whatever the exit code of its scanner is. No output, output that is not
# one valid check of that scanner, or a `passed` / `failed` check with an exit
# code other than 0 becomes an errored check, which the verdict resolver answers
# with BLOCKED.
#
# Invocation
# ----------
#   phase3a-test-review.sh --story-key <key> --stack <stack> <path>...
#   phase3a-test-review.sh --story-key <key> --stack <stack> --file-list <listfile>
#   phase3a-test-review.sh --help
#

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="phase3a-test-review.sh"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
$SCRIPT_NAME — Phase 3A toolkit driver for /gaia-review-test.

Usage:
  $SCRIPT_NAME --story-key <key> --stack <stack> <path>...
  $SCRIPT_NAME --story-key <key> --stack <stack> --file-list <listfile>
  $SCRIPT_NAME --help

Runs smell-detector, flakiness-analyzer, fixture-analyzer, and per-stack
tag-conformance-detector in sequence and emits a canonical
analysis-results.json (schema_version 1.0) on stdout.
EOF
}

# ---------- arg parsing ----------

STORY_KEY=""
STACK=""
PATHS=()
FILE_LIST=""
MODEL="${MODEL:-claude-opus-4-7}"
SKILL_NAME="gaia-review-test"
MAX_LINES="${MAX_LINES:-500}"

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --story-key)
      [ $# -ge 2 ] || die "--story-key requires a value"
      STORY_KEY="$2"; shift 2 ;;
    --stack)
      [ $# -ge 2 ] || die "--stack requires a value"
      STACK="$2"; shift 2 ;;
    --file-list)
      [ $# -ge 2 ] || die "--file-list requires a path"
      FILE_LIST="$2"; shift 2 ;;
    --max-lines)
      [ $# -ge 2 ] || die "--max-lines requires a number"
      MAX_LINES="$2"; shift 2 ;;
    --model)
      [ $# -ge 2 ] || die "--model requires a value"
      MODEL="$2"; shift 2 ;;
    --) shift; while [ $# -gt 0 ]; do PATHS+=("$1"); shift; done ;;
    -*) die "unknown flag: $1" ;;
    *) PATHS+=("$1"); shift ;;
  esac
done

[ -n "$STORY_KEY" ] || die "--story-key is required"
[ -n "$STACK" ] || die "--stack is required"
# Both stand in the frame of the document. A wrong one would break it for every
# check, and the schema test below would then blame the checks.
[[ "$STORY_KEY" =~ ^E[0-9]+-S[0-9]+$ ]] || die "--story-key must match E<N>-S<N> (got: $STORY_KEY)"
case "$MODEL" in
  ''|*[\"\\[:cntrl:]]*) die "--model must be a plain name (got: $MODEL)" ;;
esac

if [ -z "$FILE_LIST" ] && [ "${#PATHS[@]}" -eq 0 ]; then
  die "no input target — pass <path>... or --file-list"
fi

# ---------- run sub-scanners ----------

SMELL="$SCRIPT_DIR/smell-detector.sh"
FLAKE="$SCRIPT_DIR/flakiness-analyzer.sh"
FIXTURE="$SCRIPT_DIR/fixture-analyzer.sh"
TAG="$SCRIPT_DIR/tag-conformance-detector.sh"

for s in "$SMELL" "$FLAKE" "$FIXTURE" "$TAG"; do
  [ -x "$s" ] || die "sub-scanner not executable: $s"
done

run_with_args() {
  # Prefix args common to all sub-scanners.
  local script="$1"; shift
  if [ -n "$FILE_LIST" ]; then
    if [ "$#" -gt 0 ]; then
      "$script" "$@" --file-list "$FILE_LIST"
    else
      "$script" --file-list "$FILE_LIST"
    fi
  else
    if [ "$#" -gt 0 ]; then
      "$script" "$@" "${PATHS[@]}"
    else
      "$script" "${PATHS[@]}"
    fi
  fi
}

# errored_check <name> <reason>
errored_check() {
  printf '{"name":"%s","status":"errored","error_reason":"%s","findings":[]}' "$1" "$2"
}

# run_scanner <name> <command...> — print one check of that name, always.
# The shape is tested here without jq; the schema test below covers the rest.
run_scanner() {
  local name="$1" out rc=0 shape
  shift
  out="$("$@")" || rc=$?
  shape='^\{"name":"'"$name"'",("scope":"[a-z]+",)?"status":"(passed|failed|errored|skipped)",.*\}$'
  if [[ "$out" != *$'\n'* && "$out" =~ $shape ]] \
    && { [ "$rc" -eq 0 ] || [ "${BASH_REMATCH[2]}" = errored ]; }; then
    printf '%s' "$out"
  else
    errored_check "$name" "$name gave no valid check (exit $rc)"
  fi
}

SMELL_OUT="$(run_scanner smell-detector run_with_args "$SMELL")"
FLAKE_OUT="$(run_scanner flakiness-analyzer run_with_args "$FLAKE")"
FIXTURE_OUT="$(run_scanner fixture-analyzer run_with_args "$FIXTURE" --max-lines "$MAX_LINES")"
# Pass --strict through to tag-conformance-detector when project-config opts
# in to strict tagging. The detector itself reads the same key directly, but
# driving it from the orchestrator keeps the contract explicit and CI logs auditable.
case "${GAIA_TEST_TAGGING_STRICT:-}" in
  1|true|TRUE|True|yes|YES|on|ON)
    TAG_OUT="$(run_scanner tag-conformance-detector run_with_args "$TAG" --stack "$STACK" --strict)" ;;
  *)
    TAG_OUT="$(run_scanner tag-conformance-detector run_with_args "$TAG" --stack "$STACK")" ;;
esac

# ---------- Mutation evidence check (--zero-kill for test-review) ----------
# Reads the score only; this skill never generates or runs mutants. With the
# thresholds key absent nothing is added, so existing projects see no change.
MUT_CHECK="$SCRIPT_DIR/mutation-evidence-check.sh"
MUT_OUT=""
_tr_mut_due=""
if [ -x "$MUT_CHECK" ]; then
  # shellcheck source=../lib/mutation-config.sh
  . "$SCRIPT_DIR/../lib/mutation-config.sh"
  _tr_config="$(mutation_config_path)"
  if ! _tr_mut_thresholds="$(mutation_read_thresholds "$_tr_config" 2>&1)"; then
    printf '%s: %s\n' "$SCRIPT_NAME" "$_tr_mut_thresholds" >&2
    _tr_mut_due=1
    MUT_OUT="$("$MUT_CHECK" --story-key "$STORY_KEY" --config-error "$_tr_mut_thresholds")" \
      || MUT_OUT="$(errored_check mutation-score "mutation-evidence-check.sh failed")"
  elif [ -n "$_tr_mut_thresholds" ]; then
    _tr_mut_due=1
    _tr_code_tree="${PROJECT_PATH:-$(pwd)}"
    _tr_mut_commit="$(git -C "$_tr_code_tree" rev-parse HEAD 2>/dev/null || echo unknown)"
    _tr_story_file="$("$SCRIPT_DIR/../resolve-story-file.sh" "$STORY_KEY" 2>/dev/null || true)"
    _tr_mut_priority=""
    if [ -n "$_tr_story_file" ] && [ -f "$_tr_story_file" ]; then
      _tr_mut_priority="$(mutation_story_priority "$_tr_story_file")"
    fi
    MUT_OUT="$("$MUT_CHECK" \
      --story-key "$STORY_KEY" \
      --evidence "$(mutation_evidence_path "$STORY_KEY")" \
      --commit "$_tr_mut_commit" \
      --priority "$_tr_mut_priority" \
      --thresholds "$_tr_mut_thresholds" \
      --zero-kill)" || MUT_OUT="$(errored_check mutation-score "mutation-evidence-check.sh failed")"
  fi
  # A check that is due and prints nothing is not one that is not set up.
  if [ -n "$_tr_mut_due" ] && [ -z "$MUT_OUT" ]; then
    MUT_OUT="$(errored_check mutation-score "mutation-evidence-check.sh printed nothing")"
  fi
fi

# ---------- emit merged analysis-results.json ----------

# Each sub-scanner emits a complete JSON object that already constitutes a
# checks[] element. We just stitch them into a canonical schema document.

# print_document <check>...
print_document() {
  local check separator=""
  printf '{'
  printf '"schema_version":"1.0",'
  printf '"story_key":"%s",' "$STORY_KEY"
  printf '"skill":"%s",' "$SKILL_NAME"
  printf '"model":"%s",' "$MODEL"
  printf '"model_temperature":0,'
  printf '"checks":['
  for check in "$@"; do
    printf '%s%s' "$separator" "$check"
    separator=","
  done
  printf ']'
  printf '}\n'
}

# fits_schema <check>... — false only when a validator is there and says so.
fits_schema() {
  local rc=0
  print_document "$@" > "$WORK_DIR/document.json"
  "$BASH" "$SCRIPT_DIR/../lib/validate-artifact-schema.sh" \
    "$SCRIPT_DIR/../../schemas/analysis-results.schema.json" "$WORK_DIR/document.json" >/dev/null 2>&1 || rc=$?
  [ "$rc" -eq 0 ] || [ "$rc" -eq 3 ]
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gaia-phase3a.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

CHECKS=("$SMELL_OUT" "$FLAKE_OUT" "$FIXTURE_OUT" "$TAG_OUT")
NAMES=(smell-detector flakiness-analyzer fixture-analyzer tag-conformance-detector)
if [ -n "$MUT_OUT" ]; then
  CHECKS+=("$MUT_OUT")
  NAMES+=(mutation-score)
fi
if ! fits_schema "${CHECKS[@]}"; then
  for ((i = 0; i < ${#CHECKS[@]}; i++)); do
    fits_schema "${CHECKS[$i]}" \
      || CHECKS[$i]="$(errored_check "${NAMES[$i]}" "the check of ${NAMES[$i]} does not fit the schema")"
  done
fi
print_document "${CHECKS[@]}"

exit 0
