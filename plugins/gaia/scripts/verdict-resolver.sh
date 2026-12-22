#!/usr/bin/env bash
# verdict-resolver.sh — GAIA shared review-skill script
#
# Computes the review verdict by strict first-match-wins precedence over the
# deterministic Phase 3A artifact (analysis-results.json) and the LLM Phase 3B
# findings JSON. The LLM CANNOT override a deterministic tool failure — this is
# the LLM-cannot-override invariant.
#
# Precedence (first match wins):
#   1. Any check.status == "errored"                       -> BLOCKED
#   2. Any check.status == "failed" with blocking finding  -> REQUEST_CHANGES
#   3. Any LLM finding severity == "Critical"              -> REQUEST_CHANGES
#   3b. coverage_delta <= 0 (--coverage-delta only)        -> REQUEST_CHANGES
#   4. Otherwise                                           -> APPROVE
#
# Malformed analysis-results.json (invalid JSON, missing schema_version,
# unreadable file) -> BLOCKED with stderr error. Verdict is data, not exit code;
# the script exits 0 except on caller errors.
#
# Invocation:
#   verdict-resolver.sh [--skill <skill-name>] --analysis-results <path> --llm-findings <path>
#   verdict-resolver.sh [--gate <gate>] --register <path> [--analysis-results <path>]
#   verdict-resolver.sh --help
#
# Per-gate register scope: the findings register is shared by every review
# gate of a story. With --gate <gate>, only register entries that gate raised
# or rated count toward its verdict, and an entry several gates rated counts
# by this gate's own ratings, so one gate's open blocker never fails another
# gate. Open blockers of other gates are reported on stderr only. A blocker
# that cannot be attributed to a known gate is BLOCKED, never dropped.
# Without --gate the whole register is read (aggregate view).
# --skill stays provenance-only and does not imply a gate.
#
# The optional --skill <name> flag is the generalization hook: it accepts any
# of the twelve verdict-producing skills' `analysis-results.json` inputs
# (gaia-code-review, gaia-review-qa, gaia-review-test, gaia-test-automate,
# gaia-review-security, gaia-review-perf, gaia-review-mobile,
# gaia-validate-design-a11y, gaia-test-{e2e,perf,dast,a11y},
# gaia-test-mobile-e2e, gaia-test-device-matrix, gaia-deploy). The skill name
# is logged in stderr provenance but does NOT alter the four-rule precedence
# logic — strict first-match-wins is preserved. Omitting --skill preserves the
# legacy gaia-code-review-only behavior (backward compat).
#
# Exit codes:
#   0  — success (verdict on stdout)
#   1  — caller error (missing/unknown flag, missing required arg)
#
# Stdout: exactly one of "APPROVE" | "REQUEST_CHANGES" | "BLOCKED" (no newline
#         trailing variations beyond a single \n).
# Stderr: diagnostic messages only.
#

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="verdict-resolver.sh"

die() {
  # die <exit_code> <message…>
  local rc="$1"; shift
  printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit "$rc"
}

usage() {
  cat <<EOF
$SCRIPT_NAME — verdict resolver for GAIA review skills

Usage:
  $SCRIPT_NAME [--skill <name>] --analysis-results <path> --llm-findings <path>
  $SCRIPT_NAME [--gate <gate>] --register <path> [--analysis-results <path>]
  $SCRIPT_NAME --action-mode --analysis-results <path>
  $SCRIPT_NAME --help

Options:
  --skill <name>             Optional. Identifies the producing skill (any of
                             the twelve verdict-producing skills).
                             Logged in provenance; does not alter precedence.
                             --analysis is accepted as an alias for
                             --analysis-results.
  --action-mode              Action-skill semantics for /gaia-test-automate.
                             Reads action-skill outcome flags (placeholders,
                             mocks_sut, breaks_suite, blocking_failure) from
                             the analysis document and emits
                             APPROVE | REQUEST_CHANGES | BLOCKED per the
                             action-skill verdict table. --llm-findings is NOT
                             required in action-mode. blocking_failure is also
                             read from --execution-evidence when it is given.
  --register <path>          Shared findings register YAML. Replaces
                             --llm-findings; an unresolved blocker yields
                             REQUEST_CHANGES.
  --gate <gate>              Optional, with --register. Scopes the register
                             rule to entries this gate raised or rated
                             (code-review, qa-tests, security-review,
                             test-automate, test-review, performance-review).
                             An entry blocks this gate by its severity
                             resolution, else by this gate's own ratings.
                             Other gates' open blockers are only reported on
                             stderr. Without it the whole register is read.
  --analysis-results <path>  Path to Phase 3A analysis-results.json (required)
  --llm-findings <path>      Path to Phase 3B LLM findings JSON (required;
                             ignored under --action-mode)
  --coverage-delta <path>    Optional. Path to the coverage-delta JSON output.
                             When present, a coverage_delta <= 0 yields
                             REQUEST_CHANGES — inserted between the LLM-Critical
                             rule and the default APPROVE branch. Omitting this
                             flag preserves the original four-rule behavior.
  --execution-evidence <p>   Optional. Path to execution-evidence.json produced
                             by the QA test runner. When present,
                             required-tier timeouts yield BLOCKED and
                             required-tier non-zero exits yield REQUEST_CHANGES,
                             a mutation_check with status errored yields BLOCKED
                             and one with status failed yields REQUEST_CHANGES,
                             alongside the existing errored / failed-blocking
                             gates. Omitting this flag preserves prior behavior.
  --help                     Show this help and exit 0

Verdicts (stdout):
  BLOCKED          Any deterministic check errored (or malformed input)
  REQUEST_CHANGES  Any tool-failed-blocking OR any LLM-Critical finding
  APPROVE          Default: no errored/failed-blocking/Critical findings

Precedence is strict first-match-wins. The LLM cannot override a tool failure.
EOF
}

ANALYSIS=""
LLM=""
SKILL=""
ACTION_MODE=0
COVERAGE_DELTA=""
EXECUTION_EVIDENCE=""
REGISTER=""
GATE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --skill)
      # Optional generalization hook. Accepted but does not alter precedence.
      [ "$#" -ge 2 ] || die 1 "--skill requires a name"
      SKILL="$2"; shift 2 ;;
    --action-mode)
      # Action-skill verdict semantics for /gaia-test-automate.
      # Consumes a flat JSON document with action-skill outcome flags
      # (placeholders, mocks_sut, breaks_suite, blocking_failure) and maps
      # them to the canonical APPROVE | REQUEST_CHANGES | BLOCKED verdict.
      ACTION_MODE=1; shift 1 ;;
    --analysis-results|--analysis)
      [ "$#" -ge 2 ] || die 1 "$1 requires a path"
      ANALYSIS="$2"; shift 2 ;;
    --llm-findings)
      [ "$#" -ge 2 ] || die 1 "--llm-findings requires a path"
      LLM="$2"; shift 2 ;;
    --register)
      # Path to the shared findings register YAML file. When present,
      # --llm-findings is forbidden (LLM findings go through the register
      # instead) and --analysis-results becomes optional when not in
      # action-mode. The register rule replaces the LLM-Critical rule.
      [ "$#" -ge 2 ] || die 1 "--register requires a path"
      REGISTER="$2"; shift 2 ;;
    --gate)
      # Optional. Scopes the register rule to one review gate's entries.
      [ "$#" -ge 2 ] || die 1 "--gate requires a name"
      GATE="$2"; shift 2 ;;
    --coverage-delta)
      # Optional. Path to coverage-delta.sh JSON output. When present, a
      # coverage_delta <= 0 inserts REQUEST_CHANGES between the LLM-Critical
      # rule and the default APPROVE branch. Backward-compatible when omitted
      # (four-rule behavior preserved).
      [ "$#" -ge 2 ] || die 1 "--coverage-delta requires a path"
      COVERAGE_DELTA="$2"; shift 2 ;;
    --execution-evidence)
      # Optional. Path to execution-evidence.json produced by
      # review-common/qa-test-runner.sh. When present, contributes to
      # precedence: any required-tier timeout -> BLOCKED (rule 1 equivalent);
      # any required-tier failure -> REQUEST_CHANGES (rule 2 equivalent).
      # Backward-compatible when omitted.
      [ "$#" -ge 2 ] || die 1 "--execution-evidence requires a path"
      EXECUTION_EVIDENCE="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      die 1 "unknown argument: $1" ;;
  esac
done

# --register and --llm-findings are mutually exclusive.
if [ -n "$REGISTER" ] && [ -n "$LLM" ]; then
  die 1 "--register and --llm-findings are mutually exclusive"
fi

# --analysis-results is required unless --register is given without
# --action-mode (register-only skills have no analysis document).
if [ -n "$REGISTER" ]; then
  # action-mode always needs analysis inputs, even with register.
  if [ "$ACTION_MODE" -eq 1 ] && [ -z "$ANALYSIS" ]; then
    die 1 "missing required --analysis-results <path>"
  fi
else
  [ -n "$ANALYSIS" ] || die 1 "missing required --analysis-results <path>"
  # action-mode does not require --llm-findings (action-skill outcome flags
  # live in the analysis-results document itself).
  if [ "$ACTION_MODE" -eq 0 ]; then
    [ -n "$LLM" ] || die 1 "missing required --llm-findings <path>"
  fi
fi

if [ -n "$GATE" ] && [ -z "$REGISTER" ]; then
  die 1 "--gate requires --register"
fi
if [ -n "$GATE" ]; then
  case "$GATE" in
    code-review|qa-tests|security-review|test-automate|test-review|performance-review) ;;
    *) die 1 "unknown gate: $GATE" ;;
  esac
fi

# Provenance: log --skill if provided. Stderr is informational; does not alter
# the verdict (precedence is unchanged).
if [ -n "$SKILL" ]; then
  printf '%s: skill=%s\n' "$SCRIPT_NAME" "$SKILL" >&2
fi

command -v jq >/dev/null 2>&1 || die 1 "jq is required but not on PATH"

# When --register is given, yq is required for YAML parsing.
if [ -n "$REGISTER" ]; then
  command -v yq >/dev/null 2>&1 || {
    printf '%s: BLOCKED — yq not found on PATH\n' "$SCRIPT_NAME" >&2
    # Cannot emit here because emit() is defined below; inline it.
    printf '%s\n' "BLOCKED"
    exit 0
  }
fi

emit() {
  printf '%s\n' "$1"
  exit 0
}

# --- Register filters ---
# yq filter: unresolved entries that block in the aggregate view.
_VR_OPEN_BLOCKER='select(.disposition != "resolved")
  | select(
      (.material == true)
      or (has("severity_resolution") and .severity_resolution.resolved_blocking == true)
      or ((has("severity_resolution") | not) and
          ([.gate_ratings[] | select(.blocking == true)] | length > 0))
      or ((has("severity_resolution") | not) and
          ([.gate_ratings[] | select(.blocking == true)] | length == 0) and
          .blocking == true)
    )'

# yq condition: the entry blocks the gate named in _VR_GATE. The gate must have
# raised or rated the entry. Then, in the order written:
#   - a material rating of its own always blocks (a severity resolution cannot
#     clear material);
#   - a severity resolution decides for every gate that raised or rated it;
#   - otherwise its own blocking rating decides;
#   - an entry-level flag that no rating explains counts for all its gates, so
#     whatever blocks the aggregate view blocks at least one gate.
_VR_BLOCKS_GATE='(
    ([(.originating_gates // [])[] | select(. == strenv(_VR_GATE))] | length > 0)
    or ([.gate_ratings[] | select(.gate == strenv(_VR_GATE))] | length > 0)
  ) and (
    ([.gate_ratings[] | select(.gate == strenv(_VR_GATE) and .material == true)] | length > 0)
    or (has("severity_resolution") and .severity_resolution.resolved_blocking == true)
    or ((has("severity_resolution") | not) and
        ([.gate_ratings[] | select(.gate == strenv(_VR_GATE) and .blocking == true)] | length > 0))
    or (.material == true and ([.gate_ratings[] | select(.material == true)] | length == 0))
    or ((has("severity_resolution") | not) and .blocking == true and
        ([.gate_ratings[] | select(.blocking == true or .material == true)] | length == 0))
  )'

# yq condition: the gate name in the current node is a known review gate.
_VR_KNOWN_GATE='test("^(code-review|qa-tests|security-review|test-automate|test-review|performance-review)$")'

# _vr_ids <filter> — ids of the entries the filter keeps, comma-separated.
# Any query error is BLOCKED: it is never read as "no such entry".
_vr_ids() {
  _VR_GATE="$GATE" yq "[.entries[] | $1 | .id | tostring] | join(\", \")" "$REGISTER" 2>/dev/null
}

# _vr_scope_to_gate — narrow _VR_HAS_BLOCKER to $GATE and report the rest.
_vr_scope_to_gate() {
  local _unnamed _unknown _own _others
  printf '%s: register scope: gate=%s\n' "$SCRIPT_NAME" "$GATE" >&2

  _unnamed="$(_vr_ids 'select([.gate_ratings[] | select((type != "!!map") or ((.gate | type) != "!!str") or .gate == "")] | length > 0)')" \
    || _unnamed="(query failed)"
  if [ -n "$_unnamed" ]; then
    printf '%s: register entries with a rating that names no gate: %s -> BLOCKED\n' "$SCRIPT_NAME" "$_unnamed" >&2
    emit "BLOCKED"
  fi

  _unknown="$(_vr_ids "$_VR_OPEN_BLOCKER"' | select(
      ([.gate_ratings[] | select(.blocking == true or .material == true) | .gate | select('"$_VR_KNOWN_GATE"' | not)] | length > 0)
      or (([.gate_ratings[].gate | select('"$_VR_KNOWN_GATE"')] | length == 0) and
          ([(.originating_gates // [])[] | select('"$_VR_KNOWN_GATE"')] | length == 0))
    )')" || _unknown="(query failed)"
  if [ -n "$_unknown" ]; then
    printf '%s: open blockers that belong to no known gate: %s -> BLOCKED\n' "$SCRIPT_NAME" "$_unknown" >&2
    emit "BLOCKED"
  fi

  if ! _own="$(_vr_ids 'select(.disposition != "resolved") | select('"$_VR_BLOCKS_GATE"')')" \
     || ! _others="$(_vr_ids "$_VR_OPEN_BLOCKER"' | select(('"$_VR_BLOCKS_GATE"') | not)')"; then
    printf '%s: register query for gate %s failed -> BLOCKED\n' "$SCRIPT_NAME" "$GATE" >&2
    emit "BLOCKED"
  fi
  if [ -n "$_others" ]; then
    printf '%s: open blockers of other gates (reported only, they do not decide this verdict): %s\n' \
      "$SCRIPT_NAME" "$_others" >&2
  fi
  _VR_HAS_BLOCKER="false"
  if [ -n "$_own" ]; then
    printf '%s: open blockers of gate %s: %s\n' "$SCRIPT_NAME" "$GATE" "$_own" >&2
    _VR_HAS_BLOCKER="true"
  fi
}

# --- Register structural pre-parse (before any rule) ---
# When --register is given, parse and validate the register FIRST. A malformed
# register is always BLOCKED regardless of other inputs.
_VR_HAS_BLOCKER=""
if [ -n "$REGISTER" ]; then
  if [ ! -r "$REGISTER" ]; then
    printf '%s: register parse error: file not readable: %s\n' "$SCRIPT_NAME" "$REGISTER" >&2
    emit "BLOCKED"
  fi
  if ! yq '.' "$REGISTER" >/dev/null 2>&1; then
    printf '%s: register parse error: invalid YAML: %s\n' "$SCRIPT_NAME" "$REGISTER" >&2
    emit "BLOCKED"
  fi
  # Structural validation: schema_version, entries/gate_runs sequences,
  # each entry has required fields.
  _vr_valid="$(yq '
    .schema_version == 1
    and ((.entries | type) == "!!seq")
    and ((.gate_runs | type) == "!!seq")
    and ([.entries[] | select(
      ((. | type) != "!!map") or (.id == null) or (.disposition == null)
      or ((.blocking | type) != "!!bool")
      or ((.gate_ratings | type) != "!!seq")
    )] | length == 0)
  ' "$REGISTER" 2>/dev/null)" || _vr_valid="__err"
  case "$_vr_valid" in
    true) ;; # valid
    *)
      printf '%s: register structural validation failed: %s\n' "$SCRIPT_NAME" "$REGISTER" >&2
      emit "BLOCKED" ;;
  esac
  # Compute has-unresolved-blocker. No -e flag (under set -euo pipefail,
  # yq -e returning "false" in a command substitution aborts the script).
  _vr_entry_count="$(yq '.entries | length' "$REGISTER" 2>/dev/null)" || _vr_entry_count="__err"
  case "$_vr_entry_count" in
    0)
      printf '%s: register: empty\n' "$SCRIPT_NAME" >&2
      _VR_HAS_BLOCKER="false" ;;
    *[!0-9]*)
      printf '%s: register query returned unexpected entry count: %s\n' "$SCRIPT_NAME" "$_vr_entry_count" >&2
      emit "BLOCKED" ;;
    *)
      # The spliced filter is a constant of this script, never register data.
      _VR_HAS_BLOCKER="$(yq "[.entries[] | $_VR_OPEN_BLOCKER] | length > 0" "$REGISTER" 2>/dev/null)" || _VR_HAS_BLOCKER="__err"  # lint-pack:allow spliced-yq-jq
      if [ -n "$GATE" ]; then
        _vr_scope_to_gate
      fi
      case "$_VR_HAS_BLOCKER" in
        true|false) ;; # valid
        *)
          printf '%s: register query returned unexpected value: %s\n' "$SCRIPT_NAME" "$_VR_HAS_BLOCKER" >&2
          emit "BLOCKED" ;;
      esac
      ;;
  esac
fi

# --- 0. Malformed-input gate ---
# When --register is given and no analysis-results were provided, skip
# the analysis-results checks entirely (the register pre-parse handled it).
if [ -n "$ANALYSIS" ]; then
  if [ ! -r "$ANALYSIS" ]; then
    printf '%s: malformed analysis-results.json: file not found or unreadable: %s\n' "$SCRIPT_NAME" "$ANALYSIS" >&2
    emit "BLOCKED"
  fi

  # Parse the analysis JSON; capture jq failure as malformed.
  if ! jq -e . "$ANALYSIS" >/dev/null 2>&1; then
    printf '%s: malformed analysis-results.json: invalid JSON\n' "$SCRIPT_NAME" >&2
    emit "BLOCKED"
  fi
fi

# --- Action-skill mode ---
#
# /gaia-test-automate is an action skill, not a review skill. Its outcome
# flags live as top-level booleans / strings on the analysis document
# (no schema_version / checks[] envelope is required). Precedence:
#
#   1. blocking_failure ∈ {plan_tamper, target_outside_allowlist,
#      runner_unavailable, plan_drift, malformed_output}, in the analysis
#      document or in --execution-evidence, or evidence that
#      cannot be read                                        -> BLOCKED
#   2. placeholders == true                                   -> REQUEST_CHANGES
#   3. mocks_sut == true                                      -> REQUEST_CHANGES
#   4. breaks_suite == true                                   -> REQUEST_CHANGES
#   5. plan == "missing" || execution != "success"            -> BLOCKED (no plan / no run)
#   6. otherwise                                              -> APPROVE
if [ "$ACTION_MODE" -eq 1 ]; then
  blocking_failure="$(jq -r '.blocking_failure // ""' "$ANALYSIS" 2>/dev/null || echo "")"
  case "$blocking_failure" in
    plan_tamper|target_outside_allowlist|runner_unavailable|plan_drift|malformed_output)
      emit "BLOCKED" ;;
  esac

  if [ -n "$EXECUTION_EVIDENCE" ]; then
    if [ ! -r "$EXECUTION_EVIDENCE" ]; then
      printf '%s: execution-evidence file not readable: %s\n' "$SCRIPT_NAME" "$EXECUTION_EVIDENCE" >&2
      emit "BLOCKED"
    fi
    if ! jq -e . "$EXECUTION_EVIDENCE" >/dev/null 2>&1; then
      printf '%s: malformed execution-evidence JSON: %s\n' "$SCRIPT_NAME" "$EXECUTION_EVIDENCE" >&2
      emit "BLOCKED"
    fi
    evidence_failure="$(jq -r '.blocking_failure // ""' "$EXECUTION_EVIDENCE" 2>/dev/null || echo "")"
    case "$evidence_failure" in
      plan_tamper|target_outside_allowlist|runner_unavailable|plan_drift|malformed_output)
        emit "BLOCKED" ;;
    esac
  fi

  placeholders="$(jq -r '.placeholders // false' "$ANALYSIS" 2>/dev/null || echo "false")"
  mocks_sut="$(jq -r '.mocks_sut // false' "$ANALYSIS" 2>/dev/null || echo "false")"
  breaks_suite="$(jq -r '.breaks_suite // false' "$ANALYSIS" 2>/dev/null || echo "false")"

  if [ "$placeholders" = "true" ] || [ "$mocks_sut" = "true" ] || [ "$breaks_suite" = "true" ]; then
    emit "REQUEST_CHANGES"
  fi

  plan="$(jq -r '.plan // ""' "$ANALYSIS" 2>/dev/null || echo "")"
  execution="$(jq -r '.execution // ""' "$ANALYSIS" 2>/dev/null || echo "")"
  if [ "$plan" != "present" ] || [ "$execution" != "success" ]; then
    emit "BLOCKED"
  fi

  # Register rule in action mode: after no-plan/no-run BLOCKED, before APPROVE.
  if [ -n "$REGISTER" ] && [ "$_VR_HAS_BLOCKER" = "true" ]; then
    emit "REQUEST_CHANGES"
  fi

  emit "APPROVE"
fi

# Two-tier schema validation — skip when register-only (no analysis) or action-mode
# (action-mode inputs use a flat JSON shape, not the analysis-results schema).
if [ -n "$ANALYSIS" ] && [ "$ACTION_MODE" -eq 0 ]; then
  _vr_schema_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  _vr_schema_file="$_vr_schema_dir/../schemas/analysis-results.schema.json"
  _vr_validator="$_vr_schema_dir/lib/validate-artifact-schema.sh"
  _vr_schema_rc=0
  # When the analysis path lacks a .json extension, the validator exits 2
  # (usage error). Copy to a temp .json file to avoid a false BLOCKED.
  _vr_analysis_path="$ANALYSIS"
  _vr_tmp_json=""
  case "$ANALYSIS" in
    *.json) ;; # already has extension
    *)
      # Use mktemp -d for portability (BSD mktemp only randomizes trailing Xs).
      _vr_tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/vr-analysis-XXXXXX")"
      _vr_tmp_json="$_vr_tmp_dir/analysis.json"
      trap 'rm -rf "${_vr_tmp_dir:-}"' EXIT
      cp "$ANALYSIS" "$_vr_tmp_json"
      _vr_analysis_path="$_vr_tmp_json"
      ;;
  esac
  if [ -r "$_vr_validator" ] && [ -r "$_vr_schema_file" ]; then
    # shellcheck source=lib/validate-artifact-schema.sh
    . "$_vr_validator"
    validate_artifact_schema "$_vr_schema_file" "$_vr_analysis_path" >/dev/null 2>&1 || _vr_schema_rc=$?
    case "$_vr_schema_rc" in
      0) ;; # valid — continue
      1) # schema-invalid
        printf '%s: malformed analysis-results.json: missing schema_version or schema-invalid\n' "$SCRIPT_NAME" >&2
        emit "BLOCKED" ;;
      3) # validator absent — fall through to jq structural check
        _vr_schema_rc=3 ;;
      *) # unexpected exit (including exit 2 usage error) -> BLOCKED
        printf '%s: schema validator unexpected exit %d -> BLOCKED\n' "$SCRIPT_NAME" "$_vr_schema_rc" >&2
        emit "BLOCKED" ;;
    esac
  else
    _vr_schema_rc=3  # validator or schema not found — fall through to jq
  fi
  if [ "$_vr_schema_rc" -eq 3 ]; then
    # jq-native structural fallback. It mirrors every constraint of the
    # analysis-results schema, including the shape of each check's findings,
    # because the verdict rules below read those fields: a value the full
    # validator would reject must never reach them. skill and model must also
    # be non-empty. Any jq evaluation error is treated as invalid.
    if ! jq -e '
      def opt_str($k): (has($k) | not) or (.[$k] | type == "string");
      def str_map: type == "object" and all(.[]; type == "string");
      type == "object"
      and .schema_version == "1.0"
      and (.story_key | type == "string")
      and (.story_key | test("^E[0-9]+-S[0-9]+$"))
      and ((.skill | type == "string") and (.skill | length > 0))
      and ((.model | type == "string") and (.model | length > 0))
      and opt_str("skill_version")
      and opt_str("prompt_hash")
      and ((has("model_temperature") | not)
           or (.model_temperature | type == "number" and . >= 0 and . <= 2))
      and ((has("tool_versions") | not) or (.tool_versions | str_map))
      and ((has("file_hashes") | not) or (.file_hashes | str_map))
      and (.checks | type == "array")
      and all(.checks[];
        type == "object"
        and (.name | type == "string")
        and (.status | type == "string")
        and (.status as $s | ["passed","failed","errored","skipped"] | index($s) != null)
        and opt_str("scope")
        and opt_str("skip_reason")
        and opt_str("error_reason")
        and ((has("findings") | not)
             or ((.findings | type == "array")
                 and all(.findings[];
                   type == "object"
                   and opt_str("file")
                   and opt_str("severity")
                   and opt_str("rule")
                   and opt_str("message")
                   and ((has("line") | not)
                        or (.line | type == "number" and . >= 0 and floor == .))
                   and ((has("blocking") | not) or (.blocking | type == "boolean"))
                 )))
      )
    ' "$ANALYSIS" >/dev/null 2>&1; then
      printf '%s: malformed analysis-results.json: missing schema_version or required fields\n' "$SCRIPT_NAME" >&2
      emit "BLOCKED"
    fi
  fi
  # Temp .json copy cleaned up by EXIT trap (set at mktemp -d above).
fi

# LLM findings file: fail closed on any defect. Aligned with the sibling
# verdict scripts (test-dast, test-perf) — every failure path is BLOCKED
# with a diagnostic:
#   - not readable (missing or permission)        -> BLOCKED
#   - zero-byte                                   -> BLOCKED
#   - invalid/truncated JSON or multi-document    -> BLOCKED
#   - valid JSON but wrong shape (must be a single object whose "findings"
#     key is an array of objects)                 -> BLOCKED
# Skip when --register is given (LLM findings go through the register).
LLM_OK=0
if [ -z "$REGISTER" ]; then
  if [ ! -f "$LLM" ]; then
    printf '%s: LLM-findings path is not a regular file: %s\n' "$SCRIPT_NAME" "$LLM" >&2
    emit "BLOCKED"
  fi
  if [ ! -r "$LLM" ]; then
    printf '%s: LLM-findings file not readable: %s\n' "$SCRIPT_NAME" "$LLM" >&2
    emit "BLOCKED"
  fi
  if [ ! -s "$LLM" ]; then
    printf '%s: LLM-findings file is empty: %s\n' "$SCRIPT_NAME" "$LLM" >&2
    emit "BLOCKED"
  fi
  # Single-document shape check via jq -s (slurp mode). Rejects
  # multi-document concatenation, bare arrays/scalars, missing .findings
  # key, and .findings that is not an array. Captures both stdout and
  # stderr so parse errors and "false" are both visible.
  _llm_shape_out=""
  if ! _llm_shape_out="$(jq -e -s \
    'length == 1
     and (.[0] | type == "object")
     and (.[0].findings | type == "array")' \
    "$LLM" 2>&1)"; then
    if printf '%s' "$_llm_shape_out" | grep -qi 'parse error\|unexpected\|invalid'; then
      printf '%s: malformed LLM-findings JSON: %s: %s\n' "$SCRIPT_NAME" "$LLM" "$_llm_shape_out" >&2
    else
      printf '%s: LLM-findings JSON has wrong shape (expected single object with findings array): %s\n' "$SCRIPT_NAME" "$LLM" >&2
    fi
    emit "BLOCKED"
  fi
  # Element-level validation: every findings entry must be an object with
  # a severity key. Catches null, empty-object, and missing-severity entries.
  # Empty arrays pass (jq `all` on empty is true).
  if ! jq -e '
    .findings | all(type == "object" and has("severity"))
  ' "$LLM" >/dev/null 2>&1; then
    printf '%s: LLM-findings entries must be objects with a severity key: %s\n' "$SCRIPT_NAME" "$LLM" >&2
    emit "BLOCKED"
  fi
  LLM_OK=1
fi

# _vr_pred <label> <file> <filter> — evaluate a verdict predicate with jq -e.
# Returns 0 when the filter yields true and 1 when it yields false. Any other
# jq status (a filter that cannot be evaluated against this document, an
# unreadable file, no output) is BLOCKED: an evaluation error is never read
# as "no blocker found".
_vr_pred() {
  local _label="$1" _file="$2" _filter="$3" _rc=0
  jq -e "$_filter" "$_file" >/dev/null 2>&1 || _rc=$?
  case "$_rc" in
    0) return 0 ;;
    1) return 1 ;;
    *)
      printf '%s: %s predicate could not be evaluated (jq exit %d) -> BLOCKED\n' \
        "$SCRIPT_NAME" "$_label" "$_rc" >&2
      emit "BLOCKED" ;;
  esac
}

# --- Execution-evidence pre-check ---
# When --execution-evidence is provided, parse the document up front so the
# timeout / required-failure precedence rules can be applied alongside the
# existing errored / failed-blocking rules.
EE_OK=0
if [ -n "$EXECUTION_EVIDENCE" ]; then
  if [ ! -r "$EXECUTION_EVIDENCE" ]; then
    printf '%s: execution-evidence file not readable: %s\n' "$SCRIPT_NAME" "$EXECUTION_EVIDENCE" >&2
    emit "BLOCKED"
  fi
  if ! jq -e . "$EXECUTION_EVIDENCE" >/dev/null 2>&1; then
    printf '%s: malformed execution-evidence JSON: %s\n' "$SCRIPT_NAME" "$EXECUTION_EVIDENCE" >&2
    emit "BLOCKED"
  fi
  EE_OK=1
fi

# --- 1. errored check -> BLOCKED ---
# Rules 1, 2 read from ANALYSIS; skip when register-only (no analysis).
if [ -n "$ANALYSIS" ]; then
if _vr_pred "errored-check" "$ANALYSIS" '[.checks[]? | select(.status == "errored")] | length > 0'; then
  emit "BLOCKED"
fi
fi  # end of [ -n "$ANALYSIS" ] conditional (rule 1)

# --- 1a. execution-evidence: mutation-score check errored -> BLOCKED ---
if [ "$EE_OK" = "1" ] \
   && [ "$(jq -r '.mutation_check.status // ""' "$EXECUTION_EVIDENCE" 2>/dev/null)" = "errored" ]; then
  printf '%s: mutation-score check errored -> BLOCKED\n' "$SCRIPT_NAME" >&2
  emit "BLOCKED"
fi

# --- 1b. execution-evidence: required-tier timeout -> BLOCKED ---
# Runs even without --analysis-results (register-only skills with execution
# evidence must still honour the timed-out-suite rule).
if [ "$EE_OK" = "1" ]; then
  if _vr_pred "execution-evidence skipped" "$EXECUTION_EVIDENCE" '(.skipped == true) | not'; then
    # Reject non-object entries in suites array (strings, numbers, nulls).
    if _vr_pred "suite-shape" "$EXECUTION_EVIDENCE" '[.suites[]? | select(type != "object")] | length > 0'; then
      printf '%s: non-object entry in suites array -> BLOCKED\n' "$SCRIPT_NAME" >&2
      emit "BLOCKED"
    fi
    # Required-suite timeout: check presence first, then extract names.
    # The trigger (count > 0) must not depend on name extraction — a jq
    # error in the name list must never cause the rule to fall through.
    if _vr_pred "required-suite timeout" "$EXECUTION_EVIDENCE" '[.suites[]? | select(type == "object") | select(.required != false)
        | select((.timeout // false) == true)] | length > 0'; then
      _timed_suites="$(jq -r '[.suites[]? | select(type == "object") | select(.required != false)
        | select((.timeout // false) == true) | (.name // "unnamed" | tostring)] | join(", ")
      ' "$EXECUTION_EVIDENCE" 2>/dev/null)" || _timed_suites="(name extraction failed)"
      printf '%s: required test suite timed out: %s -> BLOCKED\n' "$SCRIPT_NAME" "$_timed_suites" >&2
      emit "BLOCKED"
    fi
  fi
fi

# --- 2a0. execution-evidence: mutation-score check failed -> REQUEST_CHANGES ---
if [ "$EE_OK" = "1" ] \
   && [ "$(jq -r '.mutation_check.status // ""' "$EXECUTION_EVIDENCE" 2>/dev/null)" = "failed" ]; then
  printf '%s: mutation-score check failed -> REQUEST_CHANGES\n' "$SCRIPT_NAME" >&2
  emit "REQUEST_CHANGES"
fi

# --- 2a. execution-evidence: required-tier failure -> REQUEST_CHANGES ---
if [ "$EE_OK" = "1" ]; then
  if _vr_pred "execution-evidence skipped" "$EXECUTION_EVIDENCE" '(.skipped == true) | not'; then
    # Required-suite failure: check presence first, then extract names.
    if _vr_pred "required-suite failure" "$EXECUTION_EVIDENCE" '[.suites[]? | select(type == "object") | select(.required != false)
        | select((.timeout // false) == false)
        | select((.exit_code // 0) != 0)] | length > 0'; then
      _failed_suites="$(jq -r '[.suites[]? | select(type == "object") | select(.required != false)
        | select((.timeout // false) == false)
        | select((.exit_code // 0) != 0) | (.name // "unnamed" | tostring)] | join(", ")
      ' "$EXECUTION_EVIDENCE" 2>/dev/null)" || _failed_suites="(name extraction failed)"
      printf '%s: required test suite failed (non-zero exit): %s -> REQUEST_CHANGES\n' "$SCRIPT_NAME" "$_failed_suites" >&2
      emit "REQUEST_CHANGES"
    fi
  fi
fi

# --- 2. tool-failed-blocking -> REQUEST_CHANGES ---
if [ -n "$ANALYSIS" ]; then
# A check is failed-blocking if status == "failed". A failed check with no
# findings is still treated as blocking (the tool itself signaled failure).
# When findings exist we additionally honor an explicit blocking=true marker.
#
# Note: the original idiom `(.blocking // true)` was buggy — jq's `//`
# operator returns the RHS when the LHS is `null` OR `false`. So explicit
# `"blocking": false` findings were being inflated to blocking, and the
# resolver returned REQUEST_CHANGES even for purely advisory results. The
# corrected form distinguishes null (use default true) from false (use
# false): `if .blocking == null then true else .blocking end`.
if _vr_pred "failed-blocking check" "$ANALYSIS" '
  [.checks[]?
    | select(.status == "failed")
    | select(
        (.findings // []) == []                                          # no findings at all -> blocking
        or any(.findings[]?; if .blocking == null then true else .blocking end)  # respect explicit false
      )
  ] | length > 0
'; then
  emit "REQUEST_CHANGES"
fi
fi  # end of [ -n "$ANALYSIS" ] conditional (rule 2)

# --- 3. LLM-Critical / Register rule ---
# When --register is given, the register rule replaces the LLM-Critical rule.
# Without --register, the existing LLM-Critical logic runs unchanged.
if [ -n "$REGISTER" ]; then
  # Register rule: REQUEST_CHANGES iff an unresolved blocker exists.
  if [ "$_VR_HAS_BLOCKER" = "true" ]; then
    emit "REQUEST_CHANGES"
  fi
else
  if [ "$LLM_OK" = "1" ]; then
    # Check for critical-severity findings. A jq runtime error (e.g.
    # malformed entry inside the findings array) is BLOCKED, not silently
    # treated as "no criticals found".
    _llm_crit_result=""
    if _llm_crit_result="$(jq -e '
      [.findings[] | select((.severity // "") | gsub("^[\\s\\t]+|[\\s\\t]+$"; "") | ascii_downcase == "critical")] | length > 0
    ' "$LLM" 2>&1)"; then
      emit "REQUEST_CHANGES"
    elif [ "$_llm_crit_result" = "false" ]; then
      : # no criticals — fall through to next rule
    else
      printf '%s: LLM-findings critical check failed (jq error): %s: %s\n' "$SCRIPT_NAME" "$LLM" "$_llm_crit_result" >&2
      emit "BLOCKED"
    fi
  fi
fi

# --- 3b. coverage-delta gate -> REQUEST_CHANGES on zero/negative ---
# Inserted between LLM-Critical and the default APPROVE branch.
# Skipped entirely when --coverage-delta is omitted (backward compat).
if [ -n "$COVERAGE_DELTA" ]; then
  if [ ! -r "$COVERAGE_DELTA" ]; then
    printf '%s: coverage-delta file not readable: %s\n' "$SCRIPT_NAME" "$COVERAGE_DELTA" >&2
    emit "BLOCKED"
  fi
  if ! jq -e . "$COVERAGE_DELTA" >/dev/null 2>&1; then
    printf '%s: malformed coverage-delta JSON: %s\n' "$SCRIPT_NAME" "$COVERAGE_DELTA" >&2
    emit "BLOCKED"
  fi
  cd_value="$(jq -r '.coverage_delta // empty' "$COVERAGE_DELTA" 2>/dev/null || echo "")"
  if [ -z "$cd_value" ]; then
    printf '%s: coverage-delta JSON missing coverage_delta field: %s\n' "$SCRIPT_NAME" "$COVERAGE_DELTA" >&2
    emit "BLOCKED"
  fi
  # Numeric comparison via awk: <= 0 -> REQUEST_CHANGES.
  if awk -v d="$cd_value" 'BEGIN{ exit !(d+0 <= 0) }'; then
    if awk -v d="$cd_value" 'BEGIN{ exit !(d+0 == 0) }'; then
      printf '%s: coverage_delta=0 (zero coverage delta) -> REQUEST_CHANGES\n' "$SCRIPT_NAME" >&2
    else
      printf '%s: coverage_delta=%s (coverage regression) -> REQUEST_CHANGES\n' "$SCRIPT_NAME" "$cd_value" >&2
    fi
    emit "REQUEST_CHANGES"
  fi
fi

# --- 4. default -> APPROVE ---
emit "APPROVE"
