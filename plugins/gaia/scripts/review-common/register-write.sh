#!/usr/bin/env bash
# register-write.sh — sole sanctioned writer for the shared findings register.
#
# Every review skill records findings, run entries and verdicts through this
# script.  The register is a per-story YAML file resolved via
# resolve-review-report-path.sh --type findings-register.
#
# Subcommands:
#   add            Append a finding (or merge into existing via dedup key)
#   merge          Explicitly merge two entries
#   resolve-severity  Record a severity resolution with rationale
#   set-disposition   Set entry disposition (open / resolved / triage); resolved
#                  needs a reason
#   triage-nonblocking  Auto-triage non-blocking open entries for a run
#   findings-rows  Write triage entries as Findings rows in the story file
#   record-run     Record a gate-run entry (with monotonic seq)
#   gate-status    Query gate status for a run (stdout: RAN / UNVERIFIED)
#   record-round   Record a new review round with gates, commit SHA and req version
#   record-round-report  Record a gate's report path, hash and verdict for a round
#   round-info     Read-only: print round status, SHA, versions, per-gate evidence
#                  the resolved findings with date, gates and reason, and
#                  round_ordinal, the round number a report written now gets;
#                  --field prints one checked value. Exit 1 only when no round is
#                  recorded, 2 on every error
#   complete-round Complete a round after all gates pass
#   assert-round-complete  Guard: exit 0 if latest round complete or legacy
#   abandon-round  Close a stopped or obsolete round with a recorded reason
#   carry-gate     Turn a selected gate of an open round into a carry
#   impact-assessment  Record changed files between two rounds
#   record-scope-revision  Record a scope change decision on an open round
#   bind-brief     Bind a correction brief to a round by path and hash
#   supersede-brief  Replace a bound brief with a rationale
#   count-rounds   Count non-passing rounds and check against the fix-cycle cap
#   record-escalation  Record escalation state on a round before asking the user
#   sign-off-finding   Record a critical-security sign-off on a finding entry
#   record-accept-override  Record an accept-override decision on a round
#   link-rule      Link a regression rule to a register entry
#   --help         Show usage
#
# Exit codes: 0 success, 1 caller/validation error, 2 malformed register.

set -euo pipefail
LC_ALL=C; export LC_ALL

SCRIPT_NAME="register-write.sh"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" >/dev/null && pwd)"
SCRIPTS_DIR="$(CDPATH='' cd -- "$SCRIPT_DIR/.." >/dev/null && pwd)"

# Source the shared locking helper.
# shellcheck source=../lib/acquire-lock.sh
. "$SCRIPTS_DIR/lib/acquire-lock.sh"

# ---------------------------------------------------------------------------
# Utilities
# ---------------------------------------------------------------------------

_rw_err() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
_rw_die() { local rc="$1"; shift; _rw_err "$*"; exit "$rc"; }

_rw_require_tool() {
  command -v "$1" >/dev/null 2>&1 || _rw_die 1 "$1 is required but not on PATH"
}

# Guard: require value to be a non-negative integer (digits only, no leading
# zeros except bare "0").
# Usage: _rw_require_integer <value> <context>
# Dies with exit code 2 when the value is empty, contains non-digit chars,
# or has a leading zero (which bash would interpret as octal).
_rw_require_integer() {
  case "$1" in
    ''|*[!0-9]*) _rw_die 2 "expected integer but got '$1' ($2)" ;;
    0) ;; # bare zero is fine
    0*) _rw_die 2 "expected integer but got '$1' ($2) (leading zero)" ;;
  esac
}

# Find entry index by field value in a register file.
# Usage: _rw_find_entry_idx <file> <field> <value>
# Prints the 0-based index or -1 if not found.
_rw_find_entry_idx() {
  local file="$1" field="$2" value="$3"
  export _RW_LOOKUP_VAL="$value"
  local idx
  idx="$(yq "[.entries[].${field}] | to_entries | map(select(.value == strenv(_RW_LOOKUP_VAL))) | .[0].key // -1" "$file" 2>/dev/null)" || idx="-1"
  unset _RW_LOOKUP_VAL
  printf '%s' "$idx"
}

# Force a yq path to a boolean value (yq strenv() converts bools to strings).
_rw_force_bool() {
  local file="$1" yq_path="$2" value="$3"
  if [ "$value" = "true" ]; then
    yq -i "${yq_path} = true" "$file"
  else
    yq -i "${yq_path} = false" "$file"
  fi
}

# Recompute top-level material and blocking flags from gate_ratings.
# Call after adding or merging gate_ratings on an entry.
_rw_recompute_blocking() {
  local tmp="$1" idx="$2" context="$3"
  local any_material
  any_material="$(yq "[.entries[$idx].gate_ratings[] | select(.material == true)] | length > 0" "$tmp" 2>/dev/null)" || any_material="false"
  if [ "$any_material" = "true" ]; then
    yq -i ".entries[$idx].material = true" "$tmp"
    yq -i ".entries[$idx].blocking = true" "$tmp"
    local existing_rationale
    existing_rationale="$(yq ".entries[$idx].blocking_rationale" "$tmp" 2>/dev/null)" || existing_rationale=""
    if [ -z "$existing_rationale" ] || [ "$existing_rationale" = "null" ] || [ "$existing_rationale" = '""' ]; then
      export _RW_AUTO_RATIONALE="auto: $context"
      yq -i ".entries[$idx].blocking_rationale = strenv(_RW_AUTO_RATIONALE)" "$tmp"
      unset _RW_AUTO_RATIONALE
    fi
  else
    yq -i ".entries[$idx].material = false" "$tmp"
  fi

  local any_blocking
  any_blocking="$(yq "[.entries[$idx].gate_ratings[] | select(.blocking == true)] | length > 0" "$tmp" 2>/dev/null)" || any_blocking="false"
  if [ "$any_blocking" = "true" ]; then
    local cur_blocking
    cur_blocking="$(yq ".entries[$idx].blocking" "$tmp" 2>/dev/null)" || cur_blocking="false"
    if [ "$cur_blocking" != "true" ]; then
      yq -i ".entries[$idx].blocking = true" "$tmp"
      export _RW_AUTO_RATIONALE="auto: $context"
      yq -i ".entries[$idx].blocking_rationale = strenv(_RW_AUTO_RATIONALE)" "$tmp"
      unset _RW_AUTO_RATIONALE
    fi
  fi
}

# Validate story key against safe pattern.
_rw_validate_key() {
  local key="$1"
  # Reject embedded newlines — a multi-line value would pass a line-based check.
  case "$key" in
    *$'\n'*) _rw_die 1 "invalid story key: contains newline" ;;
    *..* | */* | "")
      _rw_die 1 "invalid story key: $key" ;;
  esac
  if ! [[ "$key" =~ ^[A-Za-z0-9]+-[A-Za-z0-9]+(-[A-Za-z0-9_-]+)*$ ]]; then
    _rw_die 1 "invalid story key: $key"
  fi
}

# Normalise severity: case-insensitive, map template tiers.
_rw_normalise_severity() {
  local raw="$1"
  local lower
  lower="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]')"
  case "$lower" in
    warning) lower="medium" ;;
    suggestion) lower="low" ;;
  esac
  printf '%s' "$lower"
}

# Validate severity.
_rw_validate_severity() {
  case "$1" in
    critical|high|medium|low) return 0 ;;
    *) _rw_die 1 "unknown severity: $1" ;;
  esac
}

# Validate type.
_rw_validate_type() {
  case "$1" in
    bug|security|tech-debt|test-debt|code-debt|doc-debt|design-debt|process-debt|framework-defect) return 0 ;;
    *) _rw_die 1 "unknown type: $1" ;;
  esac
}

# Validate disposition.
_rw_validate_disposition() {
  case "$1" in
    open|resolved|triage) return 0 ;;
    *) _rw_die 1 "unknown disposition: $1" ;;
  esac
}

# Validate the reason for resolving a finding or for its new severity: at
# least one letter or digit, one line of UTF-8 without control and hidden
# characters, at most 500 characters. Two arguments follow the text: the option
# and what requires it.
_rw_validate_reason() {
  local reason="$1" option="$2" what="$3" hex length
  case "$reason" in
    *[[:cntrl:]]*) _rw_die 1 "$option must be a single line without control characters" ;;
  esac
  # Look at the bytes, one " xx" each: that is the same in every bash and locale.
  hex="$(printf '%s' "$reason" | od -An -v -tx1 | tr -s ' \n' ' ' | sed 's/ $//')"
  if [ -n "$hex" ] && ! grep -qE '^( [0-7][0-9a-f]| [cd][0-9a-f] [89ab][0-9a-f]| e[0-9a-f]( [89ab][0-9a-f]){2}| f[0-7]( [89ab][0-9a-f]){3})+$' <<< "$hex"; then
    _rw_die 1 "$option must be UTF-8 text"
  fi
  # C1 controls, soft hyphen, zero width space, direction marks, line and
  # paragraph separators, word joiner and its neighbours, byte order mark, tags.
  # The two joiners e2 80 8c and e2 80 8d are part of real words and signs.
  if grep -qE ' c2 [89][0-9a-f]| c2 ad| d8 9c| e2 80 (8[bef]|a[89a-e])| e2 81 (a[0-9a-f])| ef bb bf| f3 a0 8[01]' <<< "$hex"; then
    _rw_die 1 "$option must be a single line without hidden characters"
  fi
  # At least one letter or digit, in any script. The four filler letters are
  # letters for Unicode, but nobody sees them.
  printf '%s' "$reason" | jq -Rse \
    'test("(?![\\x{115F}\\x{1160}\\x{3164}\\x{FFA0}])[\\p{L}\\p{N}]")' >/dev/null 2>&1 || _rw_die 1 "$what"
  # Count characters, not bytes: leave out the second and later bytes.
  length="$(printf '%s' "$reason" | tr -d '\200-\277' | wc -c | tr -d ' ')"
  [ "$length" -le 500 ] || _rw_die 1 "$option has $length characters, at most 500 characters are allowed"
}

# Validate gate for record-run.
_rw_validate_gate() {
  case "$1" in
    code-review|qa-tests|security-review|test-automate|test-review|performance-review) return 0 ;;
    *) _rw_die 1 "unknown gate: $1" ;;
  esac
}

# Validate outcome.
_rw_validate_outcome() {
  case "$1" in
    completed|errored) return 0 ;;
    *) _rw_die 1 "unknown outcome: $1" ;;
  esac
}

# Resolve the register path for a story key.
_rw_resolve_path() {
  local key="$1"
  "$SCRIPTS_DIR/resolve-review-report-path.sh" --key "$key" --type findings-register
}

# Create new empty register file.
_rw_create_register() {
  local path="$1" key="$2"
  mkdir -p "$(dirname "$path")"
  export _RW_KEY="$key"
  cat > "$path" <<'NEWREG'
schema_version: 1
story: PLACEHOLDER_KEY
gate_runs: []
entries: []
NEWREG
  yq -i '.story = strenv(_RW_KEY)' "$path"
  unset _RW_KEY
}

# Structural validation of an existing register.  Exit 2 on failure.
_rw_validate_structure() {
  local path="$1"
  # Parse check first.
  if ! yq '.' "$path" >/dev/null 2>&1; then
    _rw_err "structural validation failed (parse error): $path"
    exit 2
  fi
  local _rw_valid
  _rw_valid="$(yq '
    .schema_version == 1
    and ((.entries | type) == "!!seq")
    and ((.gate_runs | type) == "!!seq")
    and ([.entries[] | select(
      ((. | type) != "!!map") or (.id == null) or (.disposition == null)
      or ((.blocking | type) != "!!bool")
      or ((.gate_ratings | type) != "!!seq")
    )] | length == 0)
  ' "$path" 2>/dev/null)" || _rw_valid="__err"
  case "$_rw_valid" in
    true) ;; # valid
    *)
      _rw_err "structural validation failed: $path"
      exit 2 ;;
  esac

  # Validate that every gate_runs[].seq is a genuine integer when present.
  # Check both the YAML tag (must be !!int) AND the string value (must be a
  # canonical non-negative integer: bare "0" or a digit sequence with no
  # leading zero).  An explicit !!int tag on hex, octal, negative,
  # underscored or arbitrary strings passes a type-only check, and a leading
  # zero ("009", "010") would be misread as octal by bash.  A single yq
  # expression catches all of these.
  local bad_seq
  bad_seq="$(yq '[.gate_runs[] | select(.seq != null) | select((.seq | type) != "!!int" or ((.seq | tostring | test("^(0|[1-9][0-9]*)$")) | not))] | length' "$path" 2>/dev/null)" || bad_seq="__err"
  case "$bad_seq" in
    0) ;; # all seq fields are valid integers
    *)
      _rw_err "structural validation failed (non-integer seq in gate_runs): $path"
      exit 2 ;;
  esac

  # Validate rounds[] when present.
  local rounds_type
  rounds_type="$(yq '.rounds | type' "$path" 2>/dev/null)" || _rw_die 2 "structural validation: failed to read rounds type"
  case "$rounds_type" in
    "!!null"|"") ;; # Missing or null — legacy, no rounds.
    "!!seq")
      # Each round must be a map with run_id and selected_gates sequence.
      local rounds_valid
      rounds_valid="$(yq '
        ([.rounds[] | select(
          ((. | type) != "!!map")
          or (.run_id == null)
          or ((.selected_gates | type) != "!!seq")
          or ((.selected_gates | length) == 0)
          or (.status != "open" and .status != "complete" and .status != "superseded" and .status != "abandoned")
        )] | length == 0)
        and ([.rounds[] | select(
          (.carried_gates != null) and ((.carried_gates | type) != "!!seq")
        )] | length == 0)
      ' "$path" 2>/dev/null)" || rounds_valid="__err"
      case "$rounds_valid" in
        true) ;;
        *)
          _rw_err "structural validation failed (rounds): $path"
          exit 2 ;;
      esac
      # At most one round may be in the open state.
      local open_count
      open_count="$(yq '[.rounds[] | select(.status == "open")] | length' "$path" 2>/dev/null)" || open_count="__err"
      case "$open_count" in
        0|1) ;;
        *)
          _rw_err "structural validation failed (multiple open rounds): $path"
          exit 2 ;;
      esac
      ;;
    *)
      _rw_err "structural validation failed (rounds is not a sequence): $path"
      exit 2 ;;
  esac
}

# Get next RF-n ID (highest existing + 1).
_rw_next_id() {
  local path="$1"
  local max_n
  max_n="$(yq '[.entries[].id | sub("^RF-"; "") | to_number] | max // 0' "$path" 2>/dev/null)" || max_n="0"
  case "$max_n" in
    null|"") max_n=0 ;;
  esac
  _rw_require_integer "$max_n" "max entry id"
  local next=$(( max_n + 1 ))
  printf 'RF-%d' "$next"
}

# Atomic write helper: copy to tmp, caller modifies tmp, then mv over.
_rw_atomic_start() {
  local path="$1"
  local tmp="${path}.tmp.$$"
  cp "$path" "$tmp"
  printf '%s' "$tmp"
}

_rw_atomic_finish() {
  local tmp="$1" path="$2"
  mv "$tmp" "$path"
}

_rw_atomic_abort() {
  local tmp="$1"
  rm -f "$tmp"
}

# Finish the atomic write and release the register lock.
# Usage: _rw_commit_register <tmp> <reg_path>
_rw_commit_register() {
  _rw_atomic_finish "$1" "$2"
  _RW_CLEANUP_TMP=""
  release_lock 8
  _RW_CLEANUP_FD=""
}

# Abort the in-flight atomic write, release the lock, and die.
# Reads _RW_CLEANUP_TMP (already set by every mutating subcommand).
# Usage: _rw_abort_and_die <exit_code> <message...>
_rw_abort_and_die() {
  local _rc="$1"; shift
  _rw_atomic_abort "$_RW_CLEANUP_TMP"; _RW_CLEANUP_TMP=""
  release_lock 8 2>/dev/null || true; _RW_CLEANUP_FD=""
  _rw_die "$_rc" "$*"
}

# Abort and exit cleanly (for idempotent no-ops).
# Usage: _rw_abort_and_exit [<exit_code>]
_rw_abort_and_exit() {
  _rw_atomic_abort "$_RW_CLEANUP_TMP"; _RW_CLEANUP_TMP=""
  release_lock 8 2>/dev/null || true; _RW_CLEANUP_FD=""
  exit "${1:-0}"
}

# Check brief SHA-256 integrity.
# Usage: _rw_check_brief_integrity <file> <yq_round_prefix>
# Returns 0 if integrity holds or no brief is bound, 1 on mismatch or missing.
_rw_check_brief_integrity() {
  local file="$1" prefix="$2"
  local brief_type
  brief_type="$(yq "${prefix}.brief | type" "$file" 2>/dev/null)" || {
    _rw_err "failed to read brief type"; return 1
  }
  if [ "$brief_type" = "!!map" ]; then
    local bp bs
    bp="$(yq "${prefix}.brief.path" "$file" 2>/dev/null)" || {
      _rw_err "failed to read brief path"; return 1
    }
    bs="$(yq "${prefix}.brief.sha256" "$file" 2>/dev/null)" || {
      _rw_err "failed to read brief sha256"; return 1
    }
    if [ -n "$bp" ] && [ "$bp" != "null" ]; then
      if [ ! -r "$bp" ]; then
        # Bound brief file is missing — refuse (fail closed).
        _rw_err "bound brief missing: $bp"
        return 1
      fi
      local current_bsha
      current_bsha="$(_rw_file_sha256 "$bp")" || current_bsha=""
      if [ "$current_bsha" != "$bs" ]; then
        return 1
      fi
    fi
  fi
}

# ---------------------------------------------------------------------------
# Read-only helper: collect per-gate errors for a round.
#
# Checks every selected gate (report recorded, file exists, SHA match,
# latest run outcome) and every carried gate (hop-chain, terminal outcome,
# report, SHA).  Prints the semicolon-separated error string to stdout
# (empty when all gates pass).  Exits 2 via _rw_die on any yq read failure.
#
# Usage: _rw_collect_gate_errors <file> <run_id>
# Does NOT take a lock — caller must ensure no concurrent mutation, or
# accept a point-in-time read.
# ---------------------------------------------------------------------------
_rw_collect_gate_errors() {
  local _cge_file="$1" _cge_run_id="$2"
  local _cge_errors=""

  export _RW_RUN_ID="$_cge_run_id"

  # --- selected gates ---
  local _cge_sel_count
  _cge_sel_count="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[]] | length' "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read selected_gates count"
  _rw_require_integer "$_cge_sel_count" "selected_gates count"
  local _cge_si=0
  while [ "$_cge_si" -lt "$_cge_sel_count" ]; do
    local _cge_sg
    _cge_sg="$(yq "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[$_cge_si].gate" "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read selected gate name"
    local _cge_sg_report
    _cge_sg_report="$(yq "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[$_cge_si].report_path" "$_cge_file" 2>/dev/null)" || _cge_sg_report=""

    if [ -z "$_cge_sg_report" ] || [ "$_cge_sg_report" = "null" ] || [ "$_cge_sg_report" = '""' ] || [ "$_cge_sg_report" = "" ]; then
      _cge_errors="${_cge_errors}gate $_cge_sg: no report recorded; "
      _cge_si=$((_cge_si + 1))
      continue
    fi
    if [ ! -f "$_cge_sg_report" ]; then
      _cge_errors="${_cge_errors}gate $_cge_sg: report file missing: $_cge_sg_report; "
      _cge_si=$((_cge_si + 1))
      continue
    fi

    # Re-hash the report and compare with the recorded SHA.
    local _cge_sg_rec_sha
    _cge_sg_rec_sha="$(yq "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[$_cge_si].report_sha256" "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read report SHA for gate $_cge_sg"
    if [ -z "$_cge_sg_rec_sha" ] || [ "$_cge_sg_rec_sha" = "null" ] || [ "$_cge_sg_rec_sha" = '""' ]; then
      _cge_errors="${_cge_errors}gate $_cge_sg: report recorded without SHA; "
    else
      local _cge_sg_cur_sha
      _cge_sg_cur_sha="$(_rw_file_sha256 "$_cge_sg_report")" || _cge_sg_cur_sha=""
      if [ "$_cge_sg_cur_sha" != "$_cge_sg_rec_sha" ]; then
        _cge_errors="${_cge_errors}gate $_cge_sg: report edited after recording (SHA mismatch); "
      fi
    fi

    local _cge_outcome
    _cge_outcome="$(_rw_gate_latest_outcome "$_cge_file" "$_cge_run_id" "$_cge_sg")" || _rw_die 2 "gate check: failed to read gate outcome for $_cge_sg"
    if [ "$_cge_outcome" != "completed" ]; then
      _cge_errors="${_cge_errors}gate $_cge_sg: not completed (outcome: ${_cge_outcome:-none}); "
    fi
    _cge_si=$((_cge_si + 1))
  done

  # --- carried gates ---
  local _cge_car_count
  _cge_car_count="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[]] | length' "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read carried_gates count"
  _rw_require_integer "$_cge_car_count" "carried_gates count"
  local _cge_ci=0
  while [ "$_cge_ci" -lt "$_cge_car_count" ]; do
    local _cge_cg _cge_cg_from _cge_cg_rat
    _cge_cg="$(yq "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[$_cge_ci].gate" "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read carried gate name"
    _cge_cg_from="$(yq "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[$_cge_ci].from_run" "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read carried gate from_run"
    _cge_cg_rat="$(yq "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[$_cge_ci].applicability_rationale" "$_cge_file" 2>/dev/null)" || _cge_cg_rat=""

    if [ -z "$_cge_cg_rat" ] || [ "$_cge_cg_rat" = "null" ] || [ "$_cge_cg_rat" = '""' ]; then
      _cge_errors="${_cge_errors}carried gate $_cge_cg: empty applicability rationale; "
      _cge_ci=$((_cge_ci + 1))
      continue
    fi

    # Hop-chain resolution.
    local _cge_hop_run="$_cge_cg_from" _cge_hop_gate="$_cge_cg" _cge_hops=0 _cge_visited=":"
    local _cge_terminal_found=false
    while [ "$_cge_hops" -lt 10 ]; do
      case "$_cge_visited" in
        *":$_cge_hop_run:"*) _cge_errors="${_cge_errors}carried gate $_cge_cg: cycle detected in carry chain; "; break ;;
      esac
      _cge_visited="${_cge_visited}${_cge_hop_run}:"
      _cge_hops=$((_cge_hops + 1))

      export _RW_HOP_RUN="$_cge_hop_run" _RW_HOP_GATE="$_cge_hop_gate"
      local _cge_hop_exists
      _cge_hop_exists="$(yq '[.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))] | length' "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to query hop round"
      if [ "$_cge_hop_exists" = "0" ] || [ "$_cge_hop_exists" = "null" ]; then
        unset _RW_HOP_RUN _RW_HOP_GATE
        _cge_errors="${_cge_errors}carried gate $_cge_cg: from_run $_cge_hop_run not found in rounds; "
        break
      fi

      local _cge_hop_status
      _cge_hop_status="$(yq '[.rounds[] | select(.run_id == strenv(_RW_HOP_RUN)) | .status] | .[0] // ""' "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read hop round status"
      if [ "$_cge_hop_status" = "abandoned" ]; then
        unset _RW_HOP_RUN _RW_HOP_GATE
        _cge_errors="${_cge_errors}carried gate $_cge_cg: source round $_cge_hop_run is abandoned; "
        break
      fi

      local _cge_in_hop_sel
      _cge_in_hop_sel="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).selected_gates[] | select(.gate == strenv(_RW_HOP_GATE))] | length' "$_cge_file" 2>/dev/null)" || _cge_in_hop_sel="0"
      if [ "$_cge_in_hop_sel" != "0" ] && [ "$_cge_in_hop_sel" != "null" ]; then
        local _cge_hop_outcome
        _cge_hop_outcome="$(_rw_gate_latest_outcome "$_cge_file" "$_cge_hop_run" "$_cge_hop_gate")" || _rw_die 2 "gate check: failed to read carried gate outcome for $_cge_hop_gate"
        if [ "$_cge_hop_outcome" != "completed" ]; then
          _cge_errors="${_cge_errors}carried gate $_cge_cg: not completed at terminal run $_cge_hop_run; "
        fi
        local _cge_hop_rpath _cge_hop_rsha
        _cge_hop_rpath="$(yq '(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).selected_gates[] | select(.gate == strenv(_RW_HOP_GATE)) | .report_path' "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read carried gate report path"
        _cge_hop_rsha="$(yq '(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).selected_gates[] | select(.gate == strenv(_RW_HOP_GATE)) | .report_sha256' "$_cge_file" 2>/dev/null)" || _rw_die 2 "gate check: failed to read carried gate report SHA"
        if [ -z "$_cge_hop_rpath" ] || [ "$_cge_hop_rpath" = "null" ] || [ "$_cge_hop_rpath" = '""' ] || ! [ -f "$_cge_hop_rpath" ]; then
          _cge_errors="${_cge_errors}carried gate $_cge_cg: report missing at terminal run $_cge_hop_run; "
        elif [ -n "$_cge_hop_rsha" ] && [ "$_cge_hop_rsha" != "null" ] && [ "$_cge_hop_rsha" != '""' ]; then
          local _cge_current_rsha
          _cge_current_rsha="$(_rw_file_sha256 "$_cge_hop_rpath")" || _cge_current_rsha=""
          if [ "$_cge_current_rsha" != "$_cge_hop_rsha" ]; then
            _cge_errors="${_cge_errors}carried gate $_cge_cg: report edited after recording (SHA mismatch); "
          fi
        fi
        unset _RW_HOP_RUN _RW_HOP_GATE
        _cge_terminal_found=true
        break
      fi

      local _cge_in_hop_car
      _cge_in_hop_car="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).carried_gates[] | select(.gate == strenv(_RW_HOP_GATE))] | length' "$_cge_file" 2>/dev/null)" || _cge_in_hop_car="0"
      if [ "$_cge_in_hop_car" != "0" ] && [ "$_cge_in_hop_car" != "null" ]; then
        local _cge_next_hop
        _cge_next_hop="$(yq '(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).carried_gates[] | select(.gate == strenv(_RW_HOP_GATE)) | .from_run' "$_cge_file" 2>/dev/null)" || _cge_next_hop=""
        unset _RW_HOP_RUN _RW_HOP_GATE
        _cge_hop_run="$_cge_next_hop"
        continue
      fi

      unset _RW_HOP_RUN _RW_HOP_GATE
      _cge_errors="${_cge_errors}carried gate $_cge_cg: gate not found in round $_cge_hop_run; "
      break
    done

    if [ "$_cge_hops" -ge 10 ] && [ "$_cge_terminal_found" != "true" ]; then
      _cge_errors="${_cge_errors}carried gate $_cge_cg: chain exceeds 10 hops; "
    fi

    _cge_ci=$((_cge_ci + 1))
  done

  unset _RW_RUN_ID
  printf '%s' "$_cge_errors"
}

# Get the latest gate outcome for a run, respecting scope-revision reassess seq.
# Usage: _rw_gate_latest_outcome <file> <run_id> <gate>
# Prints the outcome ("completed", "errored", or "").
_rw_gate_latest_outcome() {
  local file="$1"
  export _RW_GLO_RUN="$2" _RW_GLO_GATE="$3"
  local reassess_seq
  # Use [... | .seq] | max // 0 instead of sort_by | .[-1] to avoid yq
  # exit 1 on empty arrays ([-1] is out of range on an empty sequence).
  reassess_seq="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_GLO_RUN))).scope_revisions[] | select(.kind == "essential_missing_requirement" and (.reassessed_gates[] == strenv(_RW_GLO_GATE))) | .seq] | max // 0' "$file" 2>/dev/null)" || _rw_die 2 "failed to compute reassess_seq for gate $3"
  # Normalise empty/null to 0.
  case "$reassess_seq" in
    ""|null) reassess_seq="0" ;;
  esac
  local outcome
  if [ "$reassess_seq" != "0" ]; then
    export _RW_GLO_SEQ="$reassess_seq"
    outcome="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_GLO_RUN) and .gate == strenv(_RW_GLO_GATE) and (.seq // 0) > env(_RW_GLO_SEQ))] | sort_by(.seq // 0) | .[-1].outcome // ""' "$file" 2>/dev/null)" || outcome=""
    unset _RW_GLO_SEQ
  else
    outcome="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_GLO_RUN) and .gate == strenv(_RW_GLO_GATE))] | sort_by(.seq // 0) | .[-1].outcome // ""' "$file" 2>/dev/null)" || outcome=""
  fi
  unset _RW_GLO_RUN _RW_GLO_GATE
  printf '%s' "$outcome"
}

# Trap helper to clean up temp files and release lock on exit.
_RW_CLEANUP_TMP=""
_RW_CLEANUP_FD=""
_RW_CLEANUP_EXTRA=""
_rw_cleanup() {
  if [ -n "$_RW_CLEANUP_TMP" ] && [ -f "$_RW_CLEANUP_TMP" ]; then
    rm -f "$_RW_CLEANUP_TMP"
  fi
  # Clean up extra temp files (space-separated list).
  if [ -n "$_RW_CLEANUP_EXTRA" ]; then
    local _f
    for _f in $_RW_CLEANUP_EXTRA; do
      rm -f "$_f" 2>/dev/null || true
    done
  fi
  if [ -n "$_RW_CLEANUP_FD" ]; then
    release_lock "$_RW_CLEANUP_FD" 2>/dev/null || true
  fi
}
trap _rw_cleanup EXIT

# Create a temp file with a descriptive tag.  Registered in _RW_CLEANUP_EXTRA.
# Usage: _rw_mktemp <tag> <varname>
# Assigns the path to the caller-supplied variable via printf -v (bash 3.2+).
# Must NOT be called inside $(...) — the cleanup append would be lost.
_rw_mktemp() {
  local tag="${1:-rw}" varname="$2"
  [ -n "$varname" ] || _rw_die 1 "_rw_mktemp: varname required"
  local _rw_f
  _rw_f="$(mktemp "${TMPDIR:-/tmp}/rw-${tag}.XXXXXX")" || _rw_die 1 "mktemp failed"
  _RW_CLEANUP_EXTRA="${_RW_CLEANUP_EXTRA:+$_RW_CLEANUP_EXTRA }$_rw_f"
  printf -v "$varname" '%s' "$_rw_f"
}

# SHA-256 helper — portable across macOS (shasum) and Linux (sha256sum).
# Reads stdin, prints the 64-hex digest.
_rw_sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    _rw_die 1 "neither shasum nor sha256sum found"
  fi
}

# Compute the SHA-256 of a file, print just the hex.
_rw_file_sha256() {
  _rw_sha256 < "$1"
}

# _rw_parse_report_verdict — REMOVED.
# The verdict is now supplied as an explicit --verdict argument on
# record-round-report.  The caller passes the verdict that the review step
# recorded for the gate (the same value given to review-gate.sh update).
# Report text is never read for verdict purposes.

# Validate a round run-id against the canonical pattern.
_rw_validate_round_id() {
  local id="$1"
  # Reject embedded newlines — a multi-line value would pass a line-based check.
  case "$id" in
    *$'\n'*) _rw_die 1 "invalid round run-id: contains newline" ;;
  esac
  if ! [[ "$id" =~ ^round-[0-9]{8}T[0-9]{6}Z-[0-9]+$ ]]; then
    _rw_die 1 "invalid round run-id: $id"
  fi
}

# Validate a run-id: accept either the round pattern or the standalone pattern.
# Rejects embedded newlines.
_rw_validate_run_id() {
  local id="$1"
  case "$id" in
    *$'\n'*) _rw_die 1 "invalid run-id: contains newline" ;;
  esac
  # Round pattern or standalone (alphanumeric with hyphens).
  if [[ "$id" =~ ^round-[0-9]{8}T[0-9]{6}Z-[0-9]+$ ]]; then
    return 0
  fi
  if [[ "$id" =~ ^[A-Za-z0-9][-A-Za-z0-9]*$ ]]; then
    return 0
  fi
  _rw_die 1 "invalid run-id: $id"
}

# Resolve the HEAD commit SHA from a --repo path.
# Prints the 40- or 64-hex SHA; exits 1 on failure.
_rw_resolve_code_tree() {
  local repo="$1"
  local inside
  inside="$(git -C "$repo" rev-parse --is-inside-work-tree 2>/dev/null)" || _rw_die 1 "not inside a git work tree: $repo"
  [ "$inside" = "true" ] || _rw_die 1 "not inside a git work tree: $repo"
  local sha
  sha="$(git -C "$repo" rev-parse HEAD 2>/dev/null)" || _rw_die 1 "failed to resolve HEAD in: $repo"
  # Reject embedded newlines — a multi-line value would pass a line-based check.
  case "$sha" in
    *$'\n'*) _rw_die 1 "HEAD is not a valid hex SHA: contains newline" ;;
  esac
  if ! [[ "$sha" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then
    _rw_die 1 "HEAD is not a valid hex SHA: $sha"
  fi
  printf '%s' "$sha"
}

# Fence-aware requirement-version helper.
# Extracts the Acceptance Criteria block, normalises it, and prints sha256:<hex>.
_rw_compute_requirement_version() {
  local story_file="$1"
  [ -f "$story_file" ] || _rw_die 1 "story file not found: $story_file"

  local normalised
  normalised="$(awk '
    BEGIN { collecting = 0; fence = 0 }
    /^```/ { fence = 1 - fence }
    /^## Acceptance Criteria/ && fence == 0 { collecting = 1; next }
    /^## / && collecting == 1 && fence == 0 { exit }
    collecting == 1 { print }
  ' "$story_file" \
    | tr -d '\r' \
    | sed 's/[[:space:]]*$//' \
    | sed 's/^\([[:space:]]*\)- \[[xX]\]/\1- [ ]/' \
    | awk '{ lines[NR]=$0 } END { e=NR; while(e>0 && lines[e]~/^[[:space:]]*$/) e--; for(i=1;i<=e;i++) print lines[i] }'
  )" || _rw_die 1 "failed to extract AC block from: $story_file"

  [ -n "$normalised" ] || _rw_die 1 "no Acceptance Criteria block found in: $story_file"

  local hash
  hash="$(printf '%s' "$normalised" | _rw_sha256)" || _rw_die 1 "sha256 computation failed"
  printf 'sha256:%s' "$hash"
}

# Resolve the story file path for a given story key.
_rw_resolve_story_file() {
  local key="$1"
  "$SCRIPTS_DIR/resolve-story-file.sh" "$key"
}

# ---------------------------------------------------------------------------
# Subcommand: add
# ---------------------------------------------------------------------------

# _rw_keep_unrated_blocks <file> <entry index> <number of new ratings> [reopened]
# Some blocks stand in no rating: a severity resolution raised the finding, or
# only the flag of the entry says so. Such a block counts for every gate of the
# entry, and it would be lost for them when the resolution goes away or another
# gate rates the entry. So it is written into the latest rating of each gate.
# The new ratings at the end of the list are left alone. An entry that is
# lowered with a reason has no such block, nor one that is resolved, unless
# the caller reopens it.
_rw_keep_unrated_blocks() {
  local kept
  kept="$(yq -o=json ".entries[$2]" "$1" | jq -c --argjson new "$3" --arg how "${4:-}" '
    . as $e | (.gate_ratings | length - $new) as $n | .gate_ratings[:$n] as $r
    | (.severity_resolution.resolved_blocking? == true) as $raised
    | (.blocking == true and (has("severity_resolution") | not)
       and ($r | any(.blocking == true or .material == true) | not)) as $flag
    | (.material == true and ($r | any(.material == true) | not)) as $material
    | ("kept: " + (if $raised then $e.severity_resolution.rationale else $e.blocking_rationale end // "")) as $note
    | if (.disposition == "resolved" and $how != "reopened") or (($raised or $flag or $material) | not) then empty
      else reduce (((.originating_gates // []) + [$r[].gate]) | unique[]) as $g ($r;
          ({gate: $g, severity: $e.severity, material: false}
            + (map(select(.gate == $g)) | last // {})) as $last
          | (map(.gate == $g) | rindex(true) // length) as $at
          | if $material then .[$at] = $last + {blocking: true, material: true, note: $note}
            elif any(.[]; .gate == $g and .blocking == true) then .
            else .[$at] = $last + {blocking: true, note: $note} end)
        | . + $e.gate_ratings[$n:]
      end')" || return 1
  [ -n "$kept" ] || return 0
  _RW_KEPT="$kept" yq -i ".entries[$2].gate_ratings = (strenv(_RW_KEPT) | from_json)" "$1"
}

_rw_cmd_add() {
  local key="" defect="" ftype="" severity="" gate="" evidence="" impact=""
  local reproduction="" material=false blocking="" blocking_rationale=""
  local requirement_or_risk="" dedup_key="" owasp_category=""
  local pattern_class=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --defect) [ "$#" -ge 2 ] || _rw_die 1 "--defect requires a value"; defect="$2"; shift 2 ;;
      --type) [ "$#" -ge 2 ] || _rw_die 1 "--type requires a value"; ftype="$2"; shift 2 ;;
      --severity) [ "$#" -ge 2 ] || _rw_die 1 "--severity requires a value"; severity="$2"; shift 2 ;;
      --gate) [ "$#" -ge 2 ] || _rw_die 1 "--gate requires a value"; gate="$2"; shift 2 ;;
      --evidence) [ "$#" -ge 2 ] || _rw_die 1 "--evidence requires a value"; evidence="$2"; shift 2 ;;
      --impact) [ "$#" -ge 2 ] || _rw_die 1 "--impact requires a value"; impact="$2"; shift 2 ;;
      --reproduction) [ "$#" -ge 2 ] || _rw_die 1 "--reproduction requires a value"; reproduction="$2"; shift 2 ;;
      --owasp-category) [ "$#" -ge 2 ] || _rw_die 1 "--owasp-category requires a value"; owasp_category="$2"; shift 2 ;;
      --material) material=true; shift 1 ;;
      --blocking) blocking="true"; shift 1 ;;
      --blocking-rationale) [ "$#" -ge 2 ] || _rw_die 1 "--blocking-rationale requires a value"; blocking_rationale="$2"; shift 2 ;;
      --requirement-or-risk) [ "$#" -ge 2 ] || _rw_die 1 "--requirement-or-risk requires a value"; requirement_or_risk="$2"; shift 2 ;;
      --dedup-key) [ "$#" -ge 2 ] || _rw_die 1 "--dedup-key requires a value"; dedup_key="$2"; shift 2 ;;
      --pattern-class) [ "$#" -ge 2 ] || _rw_die 1 "--pattern-class requires a value"; pattern_class="$2"; shift 2 ;;
      *) _rw_die 1 "add: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "add: --story is required"
  [ -n "$defect" ] || _rw_die 1 "add: --defect is required"
  [ -n "$ftype" ] || _rw_die 1 "add: --type is required"
  [ -n "$severity" ] || _rw_die 1 "add: --severity is required"
  [ -n "$gate" ] || _rw_die 1 "add: --gate is required"

  _rw_validate_key "$key"

  # Normalise severity.
  severity="$(_rw_normalise_severity "$severity")"
  _rw_validate_severity "$severity"
  _rw_validate_type "$ftype"

  # --pattern-class validation: slug format, critical/high only.
  if [ -n "$pattern_class" ]; then
    if ! [[ "$pattern_class" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then
      _rw_die 1 "add: --pattern-class slug must match ^[a-z0-9][a-z0-9-]*\$: $pattern_class"
    fi
    case "$severity" in
      critical|high) ;;
      *) _rw_die 1 "add: --pattern-class is only accepted on critical or high findings (got $severity)" ;;
    esac
  fi

  # material flag forces blocking.
  if [ "$material" = "true" ]; then
    blocking="true"
    if [ -z "$blocking_rationale" ]; then
      _rw_die 1 "add: --material requires --blocking-rationale"
    fi
  fi

  # Severity-to-blocking auto-derivation when --blocking not passed.
  if [ -z "$blocking" ]; then
    case "$severity" in
      critical)
        blocking="true"
        blocking_rationale="Critical severity: ${gate} rated this defect critical"
        ;;
      high)
        blocking="true"
        blocking_rationale="High severity: ${gate} rated this defect high -- meets the blocker definition (demonstrated failure or credible unresolved risk)"
        ;;
      medium|low)
        blocking="false"
        ;;
    esac
  fi

  # When blocking is explicitly true, rationale is required.
  if [ "$blocking" = "true" ] && [ -z "$blocking_rationale" ]; then
    _rw_die 1 "add: --blocking requires --blocking-rationale"
  fi

  # Non-blocking bug with high/critical is rejected.
  if [ "$blocking" = "false" ] && [ "$ftype" = "bug" ]; then
    case "$severity" in
      critical|high)
        _rw_die 1 "add: non-blocking bug with $severity severity contradicts the blocker definition" ;;
    esac
  fi

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  # Acquire lock.
  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  # Create register if it does not exist.
  if [ ! -f "$reg_path" ]; then
    _rw_create_register "$reg_path" "$key"
  else
    _rw_validate_structure "$reg_path"
  fi

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Check for dedup match.
  local match_idx="-1"
  if [ -n "$dedup_key" ]; then
    match_idx="$(_rw_find_entry_idx "$tmp" "dedup_key" "$dedup_key")"
  fi

  if [ "$match_idx" != "-1" ] && [ "$match_idx" != "null" ]; then
    # Dedup merge into existing entry.
    _rw_dedup_merge "$tmp" "$match_idx" "$gate" "$severity" "$blocking" "$material" "$blocking_rationale" "$defect"
  else
    # New entry.
    _rw_new_entry "$tmp" "$key" "$defect" "$ftype" "$severity" "$gate" \
      "$evidence" "$impact" "$reproduction" "$material" "$blocking" \
      "$blocking_rationale" "$requirement_or_risk" "$dedup_key"
  fi

  # Store pattern_class on the entry when provided.
  if [ -n "$pattern_class" ]; then
    local pc_idx
    if [ "$match_idx" != "-1" ] && [ "$match_idx" != "null" ]; then
      pc_idx="$match_idx"
    else
      pc_idx="$(yq '.entries | length - 1' "$tmp")"
    fi
    export _RW_PATTERN_CLASS="$pattern_class"
    yq -i ".entries[$pc_idx].pattern_class = strenv(_RW_PATTERN_CLASS)" "$tmp"  # lint-pack:allow spliced-yq-jq
    unset _RW_PATTERN_CLASS
  fi

  # Store the current open round's run_id on the entry for story-check tracing.
  local _add_run_id=""
  local _rounds_type
  _rounds_type="$(yq '.rounds | type' "$tmp" 2>/dev/null)" || _rounds_type=""
  if [ "$_rounds_type" = "!!seq" ]; then
    _add_run_id="$(yq '.rounds[] | select(.status == "open") | .run_id' "$tmp" 2>/dev/null)" || _add_run_id=""
  fi
  if [ -n "$_add_run_id" ] && [ "$_add_run_id" != "null" ]; then
    local ri_idx
    if [ "$match_idx" != "-1" ] && [ "$match_idx" != "null" ]; then
      ri_idx="$match_idx"
    else
      ri_idx="$(yq '.entries | length - 1' "$tmp")"
    fi
    export _RW_ADD_RUN_ID="$_add_run_id"
    yq -i ".entries[$ri_idx].run_id = strenv(_RW_ADD_RUN_ID)" "$tmp"  # lint-pack:allow spliced-yq-jq
    unset _RW_ADD_RUN_ID
  fi

  _rw_commit_register "$tmp" "$reg_path"
}

_rw_new_entry() {
  local tmp="$1" key="$2" defect="$3" ftype="$4" severity="$5" gate="$6"
  local evidence="$7" impact="$8" reproduction="$9"
  shift 9
  local material="$1" blocking="$2" blocking_rationale="$3"
  local requirement_or_risk="$4" dedup_key="$5"

  local new_id
  new_id="$(_rw_next_id "$tmp")"

  local blocking_bool="false"
  if [ "$blocking" = "true" ]; then blocking_bool="true"; fi
  local material_bool="false"
  if [ "$material" = "true" ]; then material_bool="true"; fi

  export _RW_ID="$new_id"
  export _RW_DEFECT="$defect"
  export _RW_TYPE="$ftype"
  export _RW_SEVERITY="$severity"
  export _RW_GATE="$gate"
  export _RW_EVIDENCE="${evidence:-}"
  export _RW_IMPACT="${impact:-}"
  export _RW_REPRODUCTION="${reproduction:-}"
  export _RW_MATERIAL="$material_bool"
  export _RW_BLOCKING="$blocking_bool"
  export _RW_BLOCKING_RATIONALE="${blocking_rationale:-}"
  export _RW_REQUIREMENT_OR_RISK="${requirement_or_risk:-}"
  export _RW_DEDUP_KEY="${dedup_key:-}"
  export _RW_TIMESTAMP
  _RW_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  yq -i '
    .entries += [{
      "id": strenv(_RW_ID),
      "defect": strenv(_RW_DEFECT),
      "requirement_or_risk": strenv(_RW_REQUIREMENT_OR_RISK),
      "evidence": strenv(_RW_EVIDENCE),
      "impact": strenv(_RW_IMPACT),
      "type": strenv(_RW_TYPE),
      "severity": strenv(_RW_SEVERITY),
      "reproduction": strenv(_RW_REPRODUCTION),
      "material": env(_RW_MATERIAL),
      "blocking": env(_RW_BLOCKING),
      "blocking_rationale": strenv(_RW_BLOCKING_RATIONALE),
      "dedup_key": strenv(_RW_DEDUP_KEY),
      "originating_gates": [strenv(_RW_GATE)],
      "gate_ratings": [{
        "gate": strenv(_RW_GATE),
        "severity": strenv(_RW_SEVERITY),
        "blocking": env(_RW_BLOCKING),
        "material": env(_RW_MATERIAL)
      }],
      "owner": "",
      "priority": "",
      "disposition": "open",
      "history": [{
        "at": strenv(_RW_TIMESTAMP),
        "gate": strenv(_RW_GATE),
        "action": "created",
        "note": "initial finding"
      }]
    }]
  ' "$tmp"

  # Force boolean types (yq strenv() converts bools to strings).
  local idx
  idx="$(yq '.entries | length - 1' "$tmp")"
  _rw_force_bool "$tmp" ".entries[$idx].material" "$material_bool"
  _rw_force_bool "$tmp" ".entries[$idx].gate_ratings[0].material" "$material_bool"
  _rw_force_bool "$tmp" ".entries[$idx].blocking" "$blocking_bool"
  _rw_force_bool "$tmp" ".entries[$idx].gate_ratings[0].blocking" "$blocking_bool"

  # Write owasp_category when provided (security findings).
  if [ -n "$owasp_category" ]; then
    export _RW_OWASP="$owasp_category"
    yq -i ".entries[$idx].gate_ratings[0].owasp_category = strenv(_RW_OWASP)" "$tmp"
    unset _RW_OWASP
  fi

  unset _RW_ID _RW_DEFECT _RW_TYPE _RW_SEVERITY _RW_GATE _RW_EVIDENCE
  unset _RW_IMPACT _RW_REPRODUCTION _RW_MATERIAL _RW_BLOCKING
  unset _RW_BLOCKING_RATIONALE _RW_REQUIREMENT_OR_RISK _RW_DEDUP_KEY _RW_TIMESTAMP
}

_rw_dedup_merge() {
  local tmp="$1" idx="$2" gate="$3" severity="$4" blocking="$5"
  local material="$6" blocking_rationale="$7" defect="$8"

  local blocking_bool="false"
  if [ "$blocking" = "true" ]; then blocking_bool="true"; fi
  local material_bool="false"
  if [ "$material" = "true" ]; then material_bool="true"; fi

  export _RW_GATE="$gate"
  export _RW_SEVERITY="$severity"
  export _RW_MATERIAL="$material_bool"
  export _RW_BLOCKING="$blocking_bool"
  export _RW_TIMESTAMP
  _RW_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  # Append gate to originating_gates if not present.
  local already_present
  already_present="$(yq ".entries[$idx].originating_gates[] | select(. == strenv(_RW_GATE))" "$tmp" 2>/dev/null)" || already_present=""
  if [ -z "$already_present" ]; then
    yq -i ".entries[$idx].originating_gates += [strenv(_RW_GATE)]" "$tmp"
  fi

  # Append gate rating.
  yq -i ".entries[$idx].gate_ratings += [{
    \"gate\": strenv(_RW_GATE),
    \"severity\": strenv(_RW_SEVERITY),
    \"blocking\": env(_RW_BLOCKING),
    \"material\": env(_RW_MATERIAL)
  }]" "$tmp"

  # Force boolean types on new gate_rating.
  local gr_len
  gr_len="$(yq ".entries[$idx].gate_ratings | length" "$tmp")"
  _rw_require_integer "$gr_len" "gate_ratings length"
  local gr_last=$(( gr_len - 1 ))
  _rw_force_bool "$tmp" ".entries[$idx].gate_ratings[$gr_last].blocking" "$blocking_bool"
  _rw_force_bool "$tmp" ".entries[$idx].gate_ratings[$gr_last].material" "$material_bool"

  # Check whether an existing severity_resolution should be archived.
  # A resolution is stale only when the incoming rating is genuinely new
  # information: the gate had no prior rating, or its severity/blocking
  # changed.  Re-reporting an identical rating from the same gate keeps
  # the resolution intact so settled disagreements survive across rounds.
  local has_sr _archive_sr="false"
  has_sr="$(yq ".entries[$idx] | has(\"severity_resolution\")" "$tmp" 2>/dev/null)" || has_sr="false"
  if [ "$has_sr" = "true" ]; then
    # Look at all gate_ratings EXCEPT the one just appended (the last).
    export _RW_CHK_GATE="$gate"
    local _prev_count
    _prev_count="$(yq "[.entries[$idx].gate_ratings[0:-1] | .[] | select(.gate == strenv(_RW_CHK_GATE))] | length" "$tmp" 2>/dev/null)" || _prev_count="0"
    if [ "$_prev_count" = "0" ]; then
      # Gate had no prior rating — new information.
      _archive_sr="true"
    else
      # Gate already rated; check if the latest prior rating differs.
      local _prev_sev _prev_blk
      _prev_sev="$(yq "[.entries[$idx].gate_ratings[0:-1] | .[] | select(.gate == strenv(_RW_CHK_GATE))][-1].severity" "$tmp" 2>/dev/null)" || _prev_sev=""
      _prev_blk="$(yq "[.entries[$idx].gate_ratings[0:-1] | .[] | select(.gate == strenv(_RW_CHK_GATE))][-1].blocking" "$tmp" 2>/dev/null)" || _prev_blk=""
      if [ "$_prev_sev" != "$severity" ] || [ "$_prev_blk" != "$blocking_bool" ]; then
        _archive_sr="true"
      fi
    fi
    unset _RW_CHK_GATE
  fi

  if [ "$has_sr" != "true" ] || [ "$_archive_sr" = "true" ]; then
    _rw_keep_unrated_blocks "$tmp" "$idx" 1 reopened || _rw_die 1 "add: cannot keep the block of the entry"
  fi

  if [ "$_archive_sr" = "true" ]; then
    export _RW_HIST_TIMESTAMP="$_RW_TIMESTAMP"
    export _RW_HIST_GATE="$gate"
    yq -i ".entries[$idx].history += [{
      \"at\": strenv(_RW_HIST_TIMESTAMP),
      \"gate\": strenv(_RW_HIST_GATE),
      \"action\": \"severity_resolution_archived\",
      \"note\": \"severity_resolution moved to history on new rating\"
    }]" "$tmp"
    yq -i ".entries[$idx].history[-1].archived_resolution = .entries[$idx].severity_resolution" "$tmp"
    yq -i "del(.entries[$idx].severity_resolution)" "$tmp"
    unset _RW_HIST_TIMESTAMP _RW_HIST_GATE
  fi

  # Recompute blocking from gate_ratings.  When a severity_resolution is
  # still in effect (identical re-report), restore its resolved values
  # afterwards so the resolution is authoritative.
  _rw_recompute_blocking "$tmp" "$idx" "dedup merge from ${gate}"

  if [ "$has_sr" = "true" ] && [ "$_archive_sr" = "false" ]; then
    # Restore the resolved values — the resolution is authoritative.
    local _res_blk
    _res_blk="$(yq ".entries[$idx].severity_resolution.resolved_blocking" "$tmp" 2>/dev/null)" || _res_blk="false"
    _rw_force_bool "$tmp" ".entries[$idx].blocking" "$_res_blk"
    local _res_sev
    _res_sev="$(yq ".entries[$idx].severity_resolution.resolved_severity" "$tmp" 2>/dev/null)" || _res_sev=""
    if [ -n "$_res_sev" ] && [ "$_res_sev" != "null" ]; then
      export _RW_RES_SEV="$_res_sev"
      yq -i ".entries[$idx].severity = strenv(_RW_RES_SEV)" "$tmp"
      unset _RW_RES_SEV
    fi
  fi

  # If the existing entry is resolved, reopen it.
  local cur_disp
  cur_disp="$(yq ".entries[$idx].disposition" "$tmp" 2>/dev/null)" || cur_disp=""
  if [ "$cur_disp" = "resolved" ]; then
    yq -i ".entries[$idx].disposition = \"open\" | del(.entries[$idx].resolution)" "$tmp"
    # Record reopen in history.
    export _RW_REOPEN_TIMESTAMP="$_RW_TIMESTAMP"
    export _RW_REOPEN_GATE="$gate"
    yq -i ".entries[$idx].history += [{
      \"at\": strenv(_RW_REOPEN_TIMESTAMP),
      \"gate\": strenv(_RW_REOPEN_GATE),
      \"action\": \"reopen\",
      \"note\": \"reopened by new finding from gate\"
    }]" "$tmp"
    unset _RW_REOPEN_TIMESTAMP _RW_REOPEN_GATE
  fi

  unset _RW_GATE _RW_SEVERITY _RW_MATERIAL _RW_BLOCKING _RW_TIMESTAMP
}

# ---------------------------------------------------------------------------
# Subcommand: merge
# ---------------------------------------------------------------------------

_rw_cmd_merge() {
  local key="" source_id="" target_id=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --source-id) [ "$#" -ge 2 ] || _rw_die 1 "--source-id requires a value"; source_id="$2"; shift 2 ;;
      --target-id) [ "$#" -ge 2 ] || _rw_die 1 "--target-id requires a value"; target_id="$2"; shift 2 ;;
      *) _rw_die 1 "merge: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "merge: --story is required"
  [ -n "$source_id" ] || _rw_die 1 "merge: --source-id is required"
  [ -n "$target_id" ] || _rw_die 1 "merge: --target-id is required"

  # Self-merge is a no-op bug; reject it.
  if [ "$source_id" = "$target_id" ]; then
    _rw_die 1 "merge: source and target must differ (both are $source_id)"
  fi

  _rw_validate_key "$key"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  [ -f "$reg_path" ] || _rw_die 1 "merge: register not found: $reg_path"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find source and target indices.
  local src_idx
  src_idx="$(_rw_find_entry_idx "$tmp" "id" "$source_id")"
  local tgt_idx
  tgt_idx="$(_rw_find_entry_idx "$tmp" "id" "$target_id")"

  if [ "$src_idx" = "-1" ] || [ "$src_idx" = "null" ]; then
    _rw_die 1 "merge: source entry not found: $source_id"
  fi
  if [ "$tgt_idx" = "-1" ] || [ "$tgt_idx" = "null" ]; then
    _rw_die 1 "merge: target entry not found: $target_id"
  fi

  # Determine survivor ID: lower of source and target.
  local src_n tgt_n
  src_n="$(printf '%s' "$source_id" | sed 's/^RF-//')"
  tgt_n="$(printf '%s' "$target_id" | sed 's/^RF-//')"
  local survivor_id="$target_id"
  if [ "$src_n" -lt "$tgt_n" ]; then
    survivor_id="$source_id"
  fi

  # A resolved target is reopened below, unless the source is resolved as well.
  local reopened=""
  [ "$(yq ".entries[$src_idx].disposition" "$tmp")" = "resolved" ] || reopened="reopened"
  _rw_keep_unrated_blocks "$tmp" "$src_idx" 0 && _rw_keep_unrated_blocks "$tmp" "$tgt_idx" 0 "$reopened" \
    || _rw_die 1 "merge: cannot keep the block of the entries"
  # A blocking source makes the target block, and the reason names the source.
  # The severity is the higher one of the two.
  local merged
  merged="$(yq -o=json '.entries' "$tmp" | jq -c --argjson s "$src_idx" --argjson t "$tgt_idx" --arg id "$source_id" '
    def rank: {critical: 4, high: 3, medium: 2, low: 1}[. // ""] // 0;
    .[$s] as $src | .[$t] as $tgt
    | ($src.disposition != "resolved" and ($src.material == true or
        (if $src | has("severity_resolution") then $src.severity_resolution.resolved_blocking == true
         else any($src.gate_ratings[]; .blocking == true) end))) as $blocks
    | {severity: (if ($src.severity | rank) > ($tgt.severity | rank) then $src.severity else $tgt.severity end),
       blocking: ($blocks or $tgt.blocking == true),
       blocking_rationale: (if $blocks then
           [(if $tgt.blocking == true then $tgt.blocking_rationale else null end),
            "merged from \($id): " + (if $src.severity_resolution.resolved_blocking? == true
              then $src.severity_resolution.rationale else $src.blocking_rationale end // "")]
           | map(select(. != null and . != "")) | join("; ")
         else $tgt.blocking_rationale // "" end)}')" || _rw_die 1 "merge: cannot read the entries"

  # Union originating_gates from source into target.
  local src_gates
  src_gates="$(yq ".entries[$src_idx].originating_gates[]" "$tmp" 2>/dev/null)" || src_gates=""
  local g
  if [ -n "$src_gates" ]; then
    while IFS= read -r g; do
      [ -n "$g" ] || continue
      export _RW_MERGE_GATE="$g"
      local present
      present="$(yq ".entries[$tgt_idx].originating_gates[] | select(. == strenv(_RW_MERGE_GATE))" "$tmp" 2>/dev/null)" || present=""
      if [ -z "$present" ]; then
        yq -i ".entries[$tgt_idx].originating_gates += [strenv(_RW_MERGE_GATE)]" "$tmp"
      fi
      unset _RW_MERGE_GATE
    done <<< "$src_gates"
  fi

  # Union gate_ratings from source into target.
  _RW_MERGED="$merged" yq -i ".entries[$tgt_idx].gate_ratings += .entries[$src_idx].gate_ratings
    | .entries[$tgt_idx] *= (strenv(_RW_MERGED) | from_json)" "$tmp" \
    || _rw_die 1 "merge: cannot join the ratings"

  # Keep the reasons and the history of the source, which is removed below.
  export _RW_MERGE_FROM="$source_id" _RW_MERGE_AT
  _RW_MERGE_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  yq -i "
    .entries[$tgt_idx].history = ((.entries[$tgt_idx].history // [])
      + ((.entries[$src_idx].history // []) | map({\"merged_from\": strenv(_RW_MERGE_FROM)} + .)))" "$tmp"
  if [ "$(yq ".entries[$src_idx] | has(\"severity_resolution\")" "$tmp")" = "true" ]; then
    yq -i "
      .entries[$tgt_idx].history += [{
        \"merged_from\": strenv(_RW_MERGE_FROM),
        \"at\": strenv(_RW_MERGE_AT),
        \"gate\": \"merge\",
        \"action\": \"severity_resolution_archived\",
        \"note\": \"severity_resolution of the merged entry\",
        \"archived_resolution\": .entries[$src_idx].severity_resolution
      }]" "$tmp"
  fi
  unset _RW_MERGE_FROM _RW_MERGE_AT

  # Set survivor ID.
  export _RW_SURVIVOR_ID="$survivor_id"
  yq -i ".entries[$tgt_idx].id = strenv(_RW_SURVIVOR_ID)" "$tmp"
  unset _RW_SURVIVOR_ID

  _rw_recompute_blocking "$tmp" "$tgt_idx" "merge of ${source_id} into ${target_id}"

  # When the source was unresolved and the target is resolved, reopen the
  # target so the blocker survives consolidation.  Also archive any stale
  # severity_resolution so the verdict-resolver uses the new gate_ratings.
  local src_disp tgt_disp
  src_disp="$(yq ".entries[$src_idx].disposition" "$tmp" 2>/dev/null)" || src_disp=""
  tgt_disp="$(yq ".entries[$tgt_idx].disposition" "$tmp" 2>/dev/null)" || tgt_disp=""
  if [ "$tgt_disp" = "resolved" ] && [ "$src_disp" != "resolved" ]; then
    yq -i ".entries[$tgt_idx].disposition = \"open\" | del(.entries[$tgt_idx].resolution)" "$tmp"
  elif [ "$tgt_disp" = "resolved" ]; then
    # Both are resolved. The reason of the target stays; an entry of an older
    # version has none and takes that of the source. The gates of both count.
    if [ -z "$(yq ".entries[$tgt_idx].resolution.reason // \"\"" "$tmp")" ] \
       && [ -n "$(yq ".entries[$src_idx].resolution.reason // \"\"" "$tmp")" ]; then
      yq -i ".entries[$tgt_idx].resolution = .entries[$src_idx].resolution" "$tmp"
    fi
    if [ "$(yq ".entries[$tgt_idx] | has(\"resolution\")" "$tmp")" = "true" ]; then
      yq -i ".entries[$tgt_idx].resolution.gates = ([(.entries[$tgt_idx].resolution.gates // [])[],
        (.entries[$src_idx].resolution.gates // [])[], (.entries[$tgt_idx].originating_gates // [])[]] | unique | sort)" "$tmp"
    fi
  fi

  # Archive severity_resolution when present, so the verdict-resolver uses the
  # current gate_ratings rather than a stale resolution.  This covers three
  # cases: (a) resolved target reopened above, (b) open target with a prior
  # resolve-severity call, (c) triage target receiving a blocking merge.
  local tgt_has_sr
  tgt_has_sr="$(yq ".entries[$tgt_idx] | has(\"severity_resolution\")" "$tmp" 2>/dev/null)" || tgt_has_sr="false"
  if [ "$tgt_has_sr" = "true" ]; then
    local _merge_ts
    _merge_ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    export _RW_MERGE_TS="$_merge_ts"
    yq -i ".entries[$tgt_idx].history += [{
      \"at\": strenv(_RW_MERGE_TS),
      \"gate\": \"merge\",
      \"action\": \"severity_resolution_archived\",
      \"note\": \"severity_resolution archived on merge — merged ratings take precedence\"
    }]" "$tmp"
    yq -i ".entries[$tgt_idx].history[-1].archived_resolution = .entries[$tgt_idx].severity_resolution" "$tmp"
    yq -i "del(.entries[$tgt_idx].severity_resolution)" "$tmp"
    unset _RW_MERGE_TS
  fi

  # When a blocking source is merged into a triage target, reopen it so the
  # finding is not silently triaged away.
  tgt_disp="$(yq ".entries[$tgt_idx].disposition" "$tmp" 2>/dev/null)" || tgt_disp=""
  local tgt_blocking
  tgt_blocking="$(yq ".entries[$tgt_idx].blocking" "$tmp" 2>/dev/null)" || tgt_blocking="false"
  if [ "$tgt_disp" = "triage" ] && [ "$tgt_blocking" = "true" ]; then
    yq -i ".entries[$tgt_idx].disposition = \"open\"" "$tmp"
  fi

  # Recompute blocking with the final merged state.
  _rw_recompute_blocking "$tmp" "$tgt_idx" "merge post-resolution of ${target_id}"

  # Record merge in history.
  export _RW_MERGE_TIMESTAMP
  _RW_MERGE_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  export _RW_MERGE_NOTE="merged ${source_id} into ${target_id}"
  yq -i ".entries[$tgt_idx].history += [{
    \"at\": strenv(_RW_MERGE_TIMESTAMP),
    \"gate\": \"merge\",
    \"action\": \"merge\",
    \"note\": strenv(_RW_MERGE_NOTE)
  }]" "$tmp"
  unset _RW_MERGE_TIMESTAMP _RW_MERGE_NOTE

  # Remove source entry.
  yq -i "del(.entries[$src_idx])" "$tmp"

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: resolve-severity
# ---------------------------------------------------------------------------

_rw_cmd_resolve_severity() {
  local key="" entry_id="" severity="" blocking="" rationale=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --id) [ "$#" -ge 2 ] || _rw_die 1 "--id requires a value"; entry_id="$2"; shift 2 ;;
      --severity) [ "$#" -ge 2 ] || _rw_die 1 "--severity requires a value"; severity="$2"; shift 2 ;;
      --blocking) [ "$#" -ge 2 ] || _rw_die 1 "--blocking requires a value"; blocking="$2"; shift 2 ;;
      --rationale) [ "$#" -ge 2 ] || _rw_die 1 "--rationale requires a value"; rationale="$2"; shift 2 ;;
      *) _rw_die 1 "resolve-severity: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "resolve-severity: --story is required"
  [ -n "$entry_id" ] || _rw_die 1 "resolve-severity: --id is required"
  [ -n "$severity" ] || _rw_die 1 "resolve-severity: --severity is required"
  [ -n "$blocking" ] || _rw_die 1 "resolve-severity: --blocking is required"
  _rw_validate_reason "$rationale" "resolve-severity: --rationale" \
    "resolve-severity: requires --rationale: say why the severity changes"

  _rw_validate_key "$key"
  severity="$(_rw_normalise_severity "$severity")"
  _rw_validate_severity "$severity"

  # Normalise and validate --blocking: only true/false accepted.
  local blocking_lower
  blocking_lower="$(printf '%s' "$blocking" | tr '[:upper:]' '[:lower:]')"
  case "$blocking_lower" in
    true|false) blocking="$blocking_lower" ;;
    *) _rw_die 1 "resolve-severity: --blocking must be true or false (got: $blocking)" ;;
  esac

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"
  [ -f "$reg_path" ] || _rw_die 1 "resolve-severity: register not found: $reg_path"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find entry by ID.
  local idx
  idx="$(_rw_find_entry_idx "$tmp" "id" "$entry_id")"

  if [ "$idx" = "-1" ] || [ "$idx" = "null" ]; then
    _rw_die 1 "resolve-severity: entry not found: $entry_id"
  fi

  # Check if entry is material — cannot clear material via resolution.
  local cur_material
  cur_material="$(yq ".entries[$idx].material" "$tmp" 2>/dev/null)" || cur_material="false"
  if [ "$cur_material" = "true" ]; then
    # Material cannot be cleared.  Force blocking to true regardless.
    if [ "$blocking" = "false" ]; then
      # Resolution cannot clear material; blocking stays true.
      # We allow the resolution to be recorded but override blocking.
      blocking="true"
    fi
  fi

  # Non-blocking bug guard for resolve-severity.
  local entry_type
  entry_type="$(yq ".entries[$idx].type" "$tmp" 2>/dev/null)" || entry_type=""
  if [ "$entry_type" = "bug" ] && [ "$blocking" = "false" ]; then
    case "$severity" in
      critical|high)
        _rw_die 1 "resolve-severity: non-blocking bug with $severity severity contradicts the blocker definition" ;;
    esac
  fi

  # Write severity_resolution.
  export _RW_RSEV="$severity"
  export _RW_RRAT="$rationale"

  local blocking_val="false"
  if [ "$blocking" = "true" ]; then blocking_val="true"; fi

  yq -i ".entries[$idx].severity_resolution = {
    \"resolved_severity\": strenv(_RW_RSEV),
    \"resolved_blocking\": ${blocking_val},
    \"rationale\": strenv(_RW_RRAT)
  }" "$tmp"

  # Mirror to top level.
  yq -i ".entries[$idx].severity = strenv(_RW_RSEV)" "$tmp"
  _rw_force_bool "$tmp" ".entries[$idx].blocking" "$blocking_val"

  unset _RW_RSEV _RW_RRAT

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: set-disposition
# ---------------------------------------------------------------------------

_rw_cmd_set_disposition() {
  local key="" entry_id="" disposition="" owner="" priority="" reason="" have_reason=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --id) [ "$#" -ge 2 ] || _rw_die 1 "--id requires a value"; entry_id="$2"; shift 2 ;;
      --disposition) [ "$#" -ge 2 ] || _rw_die 1 "--disposition requires a value"; disposition="$2"; shift 2 ;;
      --owner) [ "$#" -ge 2 ] || _rw_die 1 "--owner requires a value"; owner="$2"; shift 2 ;;
      --priority) [ "$#" -ge 2 ] || _rw_die 1 "--priority requires a value"; priority="$2"; shift 2 ;;
      --reason) [ "$#" -ge 2 ] || _rw_die 1 "--reason requires a value"; reason="$2"; have_reason=1; shift 2 ;;
      *) _rw_die 1 "set-disposition: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "set-disposition: --story is required"
  [ -n "$entry_id" ] || _rw_die 1 "set-disposition: --id is required"
  [ -n "$disposition" ] || _rw_die 1 "set-disposition: --disposition is required"

  _rw_validate_key "$key"
  _rw_validate_disposition "$disposition"

  if [ "$disposition" = "triage" ]; then
    [ -n "$owner" ] || _rw_die 1 "set-disposition: triage requires --owner"
    [ -n "$priority" ] || _rw_die 1 "set-disposition: triage requires --priority"
  fi

  # A resolved finding no longer blocks, so the register must say why.
  if [ "$disposition" = "resolved" ]; then
    _rw_validate_reason "$reason" "set-disposition: --reason" \
      "set-disposition: resolved requires --reason: say why the finding no longer counts"
  elif [ "$have_reason" -eq 1 ]; then
    _rw_die 1 "set-disposition: --reason goes with --disposition resolved only"
  fi

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"
  [ -f "$reg_path" ] || _rw_die 1 "set-disposition: register not found: $reg_path"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  local idx
  idx="$(_rw_find_entry_idx "$tmp" "id" "$entry_id")"

  if [ "$idx" = "-1" ] || [ "$idx" = "null" ]; then
    _rw_die 1 "set-disposition: entry not found: $entry_id"
  fi

  # Triage guard: high/critical blocking bug cannot be triaged directly.
  if [ "$disposition" = "triage" ]; then
    local entry_type entry_sev entry_blk
    entry_type="$(yq ".entries[$idx].type" "$tmp" 2>/dev/null)" || entry_type=""
    entry_sev="$(yq ".entries[$idx].severity" "$tmp" 2>/dev/null)" || entry_sev=""
    entry_blk="$(yq ".entries[$idx].blocking" "$tmp" 2>/dev/null)" || entry_blk=""
    if [ "$entry_type" = "bug" ] && [ "$entry_blk" = "true" ]; then
      case "$entry_sev" in
        critical|high)
          _rw_die 1 "set-disposition: high/critical blocking bug cannot be triaged directly; use resolve-severity first" ;;
      esac
    fi
  fi

  yq -i ".entries[$idx].disposition = \"${disposition}\"" "$tmp"
  if [ "$disposition" = "resolved" ]; then
    # The gates are those that raised or rated the finding. The history keeps
    # the reason when the finding is reopened.
    export _RW_RES_REASON="$reason" _RW_RES_AT
    _RW_RES_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    yq -i "
      .entries[$idx].resolution = {
        \"reason\": strenv(_RW_RES_REASON),
        \"at\": strenv(_RW_RES_AT),
        \"gates\": ([(.entries[$idx].originating_gates // [])[], (.entries[$idx].gate_ratings[].gate)] | unique)
      } |
      .entries[$idx].history += [{
        \"at\": strenv(_RW_RES_AT),
        \"gate\": (.entries[$idx].resolution.gates | join(\",\")),
        \"action\": \"resolved\",
        \"note\": strenv(_RW_RES_REASON)
      }]" "$tmp"
    unset _RW_RES_REASON _RW_RES_AT
  else
    yq -i "del(.entries[$idx].resolution)" "$tmp"
  fi
  if [ -n "$owner" ]; then
    export _RW_OWNER="$owner"
    yq -i ".entries[$idx].owner = strenv(_RW_OWNER)" "$tmp"
    unset _RW_OWNER
  fi
  if [ -n "$priority" ]; then
    export _RW_PRIORITY="$priority"
    yq -i ".entries[$idx].priority = strenv(_RW_PRIORITY)" "$tmp"
    unset _RW_PRIORITY
  fi

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: triage-nonblocking
# ---------------------------------------------------------------------------

_rw_cmd_triage_nonblocking() {
  local key="" run_id=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      *) _rw_die 1 "triage-nonblocking: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "triage-nonblocking: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "triage-nonblocking: --run-id is required"

  _rw_validate_key "$key"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"
  [ -f "$reg_path" ] || _rw_die 1 "triage-nonblocking: register not found: $reg_path"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Single yq pass: triage all eligible entries at once. An entry is eligible
  # when disposition == open, blocking == false, and there is no unresolved
  # disagreement (mixed blocking ratings without a severity_resolution).
  yq -i '
    .entries[] |= (
      select(
        .disposition == "open"
        and .blocking != true
        and (
          (([.gate_ratings[] | select(.blocking == true)] | length > 0)
           and ([.gate_ratings[] | select(.blocking == false)] | length > 0)
           and (has("severity_resolution") | not)
          ) | not
        )
      ) |= (
        .disposition = "triage"
        | .owner = .originating_gates[0]
        | .priority = .severity
      )
    )
  ' "$tmp" 2>/dev/null || {
    _rw_abort_and_die 1 "triage-nonblocking: yq batch update failed"
  }

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: record-run
# ---------------------------------------------------------------------------

_rw_cmd_record_run() {
  local key="" run_id="" gate="" outcome=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --gate) [ "$#" -ge 2 ] || _rw_die 1 "--gate requires a value"; gate="$2"; shift 2 ;;
      --outcome) [ "$#" -ge 2 ] || _rw_die 1 "--outcome requires a value"; outcome="$2"; shift 2 ;;
      *) _rw_die 1 "record-run: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "record-run: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "record-run: --run-id is required"
  [ -n "$gate" ] || _rw_die 1 "record-run: --gate is required"
  [ -n "$outcome" ] || _rw_die 1 "record-run: --outcome is required"

  _rw_validate_key "$key"
  _rw_validate_run_id "$run_id"
  _rw_validate_gate "$gate"
  _rw_validate_outcome "$outcome"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  if [ ! -f "$reg_path" ]; then
    _rw_create_register "$reg_path" "$key"
  else
    _rw_validate_structure "$reg_path"
  fi

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  _rw_refuse_if_abandoned "$tmp" "$run_id" "record-run"

  # Compute monotonically increasing seq.
  local max_seq
  max_seq="$(yq '[.gate_runs[].seq // 0] | max // 0' "$tmp" 2>/dev/null)" || _rw_die 1 "record-run: failed to compute max seq"
  _rw_require_integer "$max_seq" "gate_runs max seq"
  local next_seq=$(( max_seq + 1 ))

  export _RW_RUN_ID="$run_id"
  export _RW_GATE="$gate"
  export _RW_OUTCOME="$outcome"
  export _RW_TIMESTAMP
  _RW_TIMESTAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  export _RW_SEQ="$next_seq"

  yq -i '.gate_runs += [{
    "run_id": strenv(_RW_RUN_ID),
    "gate": strenv(_RW_GATE),
    "at": strenv(_RW_TIMESTAMP),
    "outcome": strenv(_RW_OUTCOME),
    "seq": env(_RW_SEQ)
  }]' "$tmp" || _rw_die 1 "record-run: yq write failed"

  unset _RW_RUN_ID _RW_GATE _RW_OUTCOME _RW_TIMESTAMP _RW_SEQ

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: gate-status
# ---------------------------------------------------------------------------

_rw_cmd_gate_status() {
  local key="" run_id="" gate=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --gate) [ "$#" -ge 2 ] || _rw_die 1 "--gate requires a value"; gate="$2"; shift 2 ;;
      *) _rw_die 1 "gate-status: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "gate-status: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "gate-status: --run-id is required"
  [ -n "$gate" ] || _rw_die 1 "gate-status: --gate is required"

  _rw_validate_key "$key"
  _rw_validate_gate "$gate"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"
  [ -f "$reg_path" ] || { printf 'UNVERIFIED\n'; exit 0; }

  _rw_validate_structure "$reg_path"

  export _RW_RUN_ID="$run_id"
  export _RW_GATE="$gate"
  local match
  match="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_RUN_ID) and .gate == strenv(_RW_GATE))] | length' "$reg_path" 2>/dev/null)" || match="0"

  if [ "$match" = "0" ] || [ "$match" = "null" ]; then
    unset _RW_RUN_ID _RW_GATE
    printf 'UNVERIFIED\n'
    exit 0
  fi

  # Check outcome.
  local outcome
  outcome="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_RUN_ID) and .gate == strenv(_RW_GATE))][-1].outcome' "$reg_path" 2>/dev/null)" || outcome=""
  unset _RW_RUN_ID _RW_GATE

  case "$outcome" in
    completed) printf 'RAN\n' ;;
    *) printf 'UNVERIFIED\n' ;;
  esac
  exit 0
}

# ---------------------------------------------------------------------------
# Subcommand: findings-rows
# ---------------------------------------------------------------------------

_rw_cmd_findings_rows() {
  local key="" run_id=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      *) _rw_die 1 "findings-rows: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "findings-rows: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "findings-rows: --run-id is required"

  _rw_validate_key "$key"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"
  [ -f "$reg_path" ] || _rw_die 1 "findings-rows: register not found: $reg_path"

  _rw_validate_structure "$reg_path"

  # Resolve story file path.
  local story_file
  story_file="$("$SCRIPTS_DIR/resolve-story-file.sh" "$key" 2>/dev/null)" || \
    _rw_die 1 "findings-rows: cannot resolve story file for: $key"
  [ -f "$story_file" ] || _rw_die 1 "findings-rows: story file not found: $story_file"

  # Extract triage entries in a single yq pass (tab-separated fields, one
  # entry per line).  This keeps the yq spawn count constant regardless of
  # the number of entries.
  local rows_file="$reg_path.rows.$$"
  : > "$rows_file"

  # Single yq→jq pipeline: extract triage entries and format as table rows
  # in one pass.  The jq filter handles sanitisation (pipes, dashes, bracket
  # keywords, newlines) so no per-entry subprocess loop is needed.
  local emdash
  emdash="$(printf '\xe2\x80\x94')"

  if yq -o=json '[.entries[] | select(.disposition == "triage") | {
    "id": .id,
    "type": .type,
    "severity": .severity,
    "defect": .defect,
    "reproduction": (.reproduction // ""),
    "gates": (.originating_gates | join(", ")),
    "owner": (.owner // ""),
    "priority": (.priority // "")
  }]' "$reg_path" 2>/dev/null \
  | jq -r --arg emdash "$emdash" '
    def strip_brackets: until(test("\\[TRIAGED|\\[DISMISSED") | not; gsub("\\[TRIAGED"; "TRIAGED") | gsub("\\[DISMISSED"; "DISMISSED"));
    def sanitise_cell: gsub("\n"; " ") | gsub("\\|"; "/") | gsub("---[-]*"; " - - - ") | strip_brackets;
    def sanitise_repro: gsub("\n"; " ; ") | gsub("\\|"; "/") | gsub("---[-]*"; " - - - ") | strip_brackets;
    .[] |
      "| " + .id + " | " + (.type | sanitise_cell) + " | " + (.severity | sanitise_cell) +
      " | " + ((.defect | sanitise_cell) + " (gates: " + (.gates | sanitise_cell) + ")") +
      " | " + (if (.reproduction // "") != "" then
        "Reproduce: " + (.reproduction | sanitise_repro) + " " + $emdash + " owner: " + ((.owner // "") | sanitise_cell) + "; priority: " + ((.priority // "") | sanitise_cell)
      else
        $emdash + " owner: " + ((.owner // "") | sanitise_cell) + "; priority: " + ((.priority // "") | sanitise_cell)
      end) + " |"
  ' > "$rows_file" 2>"${rows_file}.err"; then
    : # pipeline succeeded
  else
    local _diag=""
    [ -s "${rows_file}.err" ] && _diag=" ($(head -1 "${rows_file}.err"))"
    rm -f "$rows_file" "${rows_file}.err"
    _rw_die 1 "findings-rows: extraction pipeline failed${_diag}"
  fi
  rm -f "${rows_file}.err"

  # If no rows, nothing to do.
  if [ ! -s "$rows_file" ]; then
    rm -f "$rows_file"
    return 0
  fi

  # Acquire story-file lock (fd 9).
  acquire_lock "${story_file}.lock" 15 9

  # Process with awk: find ## Findings section, insert rows, replace placeholder.
  # The rows are read from the temp file rather than an environment variable:
  # Linux caps a single environment string at 128 KB, so a large finding would
  # otherwise make awk fail to start.

  # Use awk to build the new file content.
  local output_file="${story_file}.tmp.$$"

  # Pass the em-dash placeholder pattern via ENVIRON so awk compares UTF-8
  # bytes correctly (no hex escapes inside awk strings).
  export _RW_PLACEHOLDER
  _RW_PLACEHOLDER="$(printf '| \xe2\x80\x94 | \xe2\x80\x94 | \xe2\x80\x94 | \xe2\x80\x94 | \xe2\x80\x94 |')"

  # Two-pass awk: first pass collects all lines and scans existing RF-IDs in
  # the Findings section.  Second pass (END block) outputs lines, inserting
  # only truly new rows after the separator.  This prevents re-insertion of
  # rows that appear later in the section.
  awk -v rowsfile="$rows_file" '
    BEGIN {
      n_rows = 0
      while ((getline row_line < rowsfile) > 0) row_arr[++n_rows] = row_line
      close(rowsfile)
      placeholder = ENVIRON["_RW_PLACEHOLDER"]

      # Collect RF-IDs from new rows.
      for (r = 1; r <= n_rows; r++) {
        if (match(row_arr[r], /RF-[0-9]+/)) {
          new_rfids[substr(row_arr[r], RSTART, RLENGTH)] = r
        }
      }
    }
    {
      lines[NR] = $0
      total = NR

      # Track Findings section boundaries.
      if ($0 ~ /^## Findings/) { findings_start = NR; in_f = 1 }
      if (in_f && NR > findings_start && $0 ~ /^## [^F]/) { findings_end = NR; in_f = 0 }

      if (in_f) {
        if (index($0, placeholder) > 0) placeholder_line = NR
        if ($0 ~ /^\|---/) { if (sep_line == 0) sep_line = NR }
        # Scan existing data rows for RF-IDs already present.
        for (rfid in new_rfids) {
          if (index($0, "| " rfid " |") > 0) delete new_rfids[rfid]
        }
      }
    }
    END {
      for (i = 1; i <= total; i++) {
        # Placeholder row: replace with all new rows.
        if (i == placeholder_line) {
          for (r = 1; r <= n_rows; r++) {
            if (row_arr[r] != "") print row_arr[r]
          }
          continue
        }
        print lines[i]
        # Insert non-duplicate rows right after the separator.
        if (i == sep_line && placeholder_line == 0) {
          for (r = 1; r <= n_rows; r++) {
            if (row_arr[r] == "") continue
            if (match(row_arr[r], /RF-[0-9]+/)) {
              rfid = substr(row_arr[r], RSTART, RLENGTH)
              if (rfid in new_rfids) print row_arr[r]
            } else {
              print row_arr[r]
            }
          }
        }
      }
    }
  ' "$story_file" > "$output_file" || {
    rm -f "$output_file" "$rows_file"
    unset _RW_PLACEHOLDER
    release_lock 9 2>/dev/null || true
    _rw_die 1 "findings-rows: failed to rewrite the story file"
  }
  rm -f "$rows_file"

  mv "$output_file" "$story_file"

  unset _RW_PLACEHOLDER

  release_lock 9 2>/dev/null || true
}

# Sanitisation of table cells (pipe, triple-dash, bracket-prefixed markers) is
# handled by the jq pipeline inside _rw_cmd_findings_rows.  The canonical
# sanitiser is the jq strip_brackets / sanitise_cell / sanitise_repro defs.
# No bash-side helpers are needed — production writes go through jq only.

# ---------------------------------------------------------------------------
# Subcommand: record-round
# ---------------------------------------------------------------------------

_rw_cmd_record_round() {
  local key="" run_id="" repo=""
  local gate_args=()
  local carry_args=()

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --repo) [ "$#" -ge 2 ] || _rw_die 1 "--repo requires a value"; repo="$2"; shift 2 ;;
      --gate) [ "$#" -ge 2 ] || _rw_die 1 "--gate requires a value"
        gate_args+=("$2"); shift 2 ;;
      --carry) [ "$#" -ge 2 ] || _rw_die 1 "--carry requires a value"
        carry_args+=("$2"); shift 2 ;;
      *) _rw_die 1 "record-round: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "record-round: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "record-round: --run-id is required"
  [ -n "$repo" ] || _rw_die 1 "record-round: --repo is required"
  [ "${#gate_args[@]}" -gt 0 ] || _rw_die 1 "a round must select at least one gate"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"

  # Resolve HEAD from --repo.
  local commit_sha
  commit_sha="$(_rw_resolve_code_tree "$repo")"

  # Resolve story file and compute requirement version.
  local story_file
  story_file="$(_rw_resolve_story_file "$key")" || _rw_die 1 "record-round: could not resolve story file for: $key"
  local req_ver
  req_ver="$(_rw_compute_requirement_version "$story_file")"

  # Parse gate args: split on first '='.
  local selected_json="[]"
  local _g_idx
  for _g_idx in "${!gate_args[@]}"; do
    local garg="${gate_args[$_g_idx]}"
    local gname="${garg%%=*}"
    local greason="${garg#*=}"
    _rw_validate_gate "$gname"
    selected_json="$(printf '%s' "$selected_json" | jq --arg g "$gname" --arg r "$greason" '. + [{"gate": $g, "reason": $r, "report_path": "", "report_sha256": ""}]')" || _rw_die 1 "record-round: jq failed building selected gates"
  done

  # Parse carry args: split on first '=' then first ':'.
  local carried_json="[]"
  local _c_idx
  for _c_idx in "${!carry_args[@]}"; do
    local carg="${carry_args[$_c_idx]}"
    local cname="${carg%%=*}"
    local crest="${carg#*=}"
    # Refuse carry values missing the <run-id>:<rationale> separator.
    case "$crest" in
      *:*) ;; # valid format
      *) _rw_die 1 "--carry needs <run-id>:<rationale> (got: $carg)" ;;
    esac
    local crun="${crest%%:*}"
    local crat="${crest#*:}"
    _rw_validate_gate "$cname"
    _rw_validate_round_id "$crun"
    [ -n "$crat" ] || _rw_die 1 "carried gate $cname: empty applicability rationale"
    carried_json="$(printf '%s' "$carried_json" | jq --arg g "$cname" --arg r "$crun" --arg a "$crat" '. + [{"gate": $g, "from_run": $r, "applicability_rationale": $a}]')" || _rw_die 1 "record-round: jq failed building carried gates"
  done

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  # Create register if missing.
  if [ ! -f "$reg_path" ]; then
    _rw_create_register "$reg_path" "$key"
  else
    _rw_validate_structure "$reg_path"
  fi

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  _rw_refuse_if_abandoned "$tmp" "$run_id" "record-round"

  # Refuse a carry taken from, or chained through, an abandoned round.
  local _rr_ci _rr_ab
  for _rr_ci in "${!carry_args[@]}"; do
    local _rr_carg="${carry_args[$_rr_ci]}"
    local _rr_cname="${_rr_carg%%=*}"
    local _rr_crest="${_rr_carg#*=}"
    _rr_ab="$(_rw_carry_chain_abandoned "$tmp" "${_rr_crest%%:*}" "$_rr_cname")" || \
      _rw_abort_and_die 2 "record-round: failed to read carry chain for gate $_rr_cname"
    [ -z "$_rr_ab" ] || \
      _rw_abort_and_die 1 "record-round: carried gate $_rr_cname comes from abandoned round $_rr_ab"
  done

  # Idempotency: if a round with the same run_id exists, compare fields.
  export _RW_RUN_ID="$run_id"
  local existing
  existing="$(yq '[.rounds[] | select(.run_id == strenv(_RW_RUN_ID))] | length' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "record-round: failed to query existing rounds"
  if [ "$existing" != "0" ] && [ "$existing" != "null" ]; then
    # Compare key fields: SHA, req version, sorted [gate,reason] pairs,
    # and sorted [gate,from_run,rationale] triples.
    local ex_sha ex_req ex_gates_reasons ex_carries
    ex_sha="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).commit_sha' "$tmp" 2>/dev/null)" || ex_sha=""
    ex_req="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).requirement_version' "$tmp" 2>/dev/null)" || ex_req=""
    # Extract existing selected/carried as JSON via yq, then normalise with jq.
    # yq -o=json on an empty sequence can emit [[]], so pipe through jq to flatten.
    ex_gates_reasons="$(yq -o=json '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates' "$tmp" 2>/dev/null \
      | jq -c '[.[] | [.gate, .reason]] | sort')" || _rw_abort_and_die 2 "record-round: failed to read existing selected gates"
    ex_carries="$(yq -o=json '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates' "$tmp" 2>/dev/null \
      | jq -c '[.[] | [.gate, .from_run, .applicability_rationale]] | sort')" || _rw_abort_and_die 2 "record-round: failed to read existing carried gates"
    local new_gates_reasons new_carries
    new_gates_reasons="$(printf '%s' "$selected_json" | jq -c '[.[] | [.gate, .reason]] | sort')" || _rw_die 1 "record-round: jq failed"
    new_carries="$(printf '%s' "$carried_json" | jq -c '[.[] | [.gate, .from_run, .applicability_rationale]] | sort')" || _rw_die 1 "record-round: jq failed"
    unset _RW_RUN_ID
    if [ "$ex_sha" = "$commit_sha" ] && [ "$ex_req" = "$req_ver" ] \
       && [ "$ex_gates_reasons" = "$new_gates_reasons" ] \
       && [ "$ex_carries" = "$new_carries" ]; then
      _rw_abort_and_exit  # Identical — no-op.
    else
      _rw_abort_and_die 1 "conflicting record-round for run-id: $run_id"
    fi
  fi
  unset _RW_RUN_ID

  # Ensure rounds key exists before supersede (avoids yq failure on missing key).
  yq -i '.rounds = (.rounds // [])' "$tmp" || _rw_abort_and_die 2 "record-round: yq failed defaulting rounds"

  # Supersede any existing open round.
  export _RW_NEW_RUN_ID="$run_id"
  yq -i '(.rounds[] | select(.status == "open")).status = "superseded" | (.rounds[] | select(.status == "superseded" and .superseded_by == null)).superseded_by = strenv(_RW_NEW_RUN_ID)' "$tmp" || _rw_abort_and_die 2 "record-round: failed to supersede previous open round"
  unset _RW_NEW_RUN_ID

  # Write selected_gates and carried_gates as JSON temp files, load via load().
  local sel_tmp car_tmp
  _rw_mktemp "sel.json" sel_tmp
  _rw_mktemp "car.json" car_tmp
  printf '%s' "$selected_json" > "$sel_tmp"
  printf '%s' "$carried_json" > "$car_tmp"

  export _RW_RUN_ID="$run_id"
  export _RW_COMMIT_SHA="$commit_sha"
  export _RW_REQ_VER="$req_ver"
  export _RW_SEL_TMP="$sel_tmp"
  export _RW_CAR_TMP="$car_tmp"

  yq -i '.rounds += [{
    "run_id": strenv(_RW_RUN_ID),
    "commit_sha": strenv(_RW_COMMIT_SHA),
    "requirement_version": strenv(_RW_REQ_VER),
    "accepted_version": strenv(_RW_REQ_VER),
    "status": "open",
    "superseded_by": null,
    "selected_gates": load(strenv(_RW_SEL_TMP)),
    "carried_gates": load(strenv(_RW_CAR_TMP)),
    "impact_assessment": null,
    "scope_revisions": [],
    "brief": null
  }]' "$tmp" || _rw_die 1 "record-round: yq write failed"

  unset _RW_RUN_ID _RW_COMMIT_SHA _RW_REQ_VER _RW_SEL_TMP _RW_CAR_TMP

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: record-round-report
# ---------------------------------------------------------------------------

_rw_cmd_record_round_report() {
  local key="" run_id="" gate="" report="" verdict=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --gate) [ "$#" -ge 2 ] || _rw_die 1 "--gate requires a value"; gate="$2"; shift 2 ;;
      --report) [ "$#" -ge 2 ] || _rw_die 1 "--report requires a value"; report="$2"; shift 2 ;;
      --verdict) [ "$#" -ge 2 ] || _rw_die 1 "--verdict requires a value"; verdict="$2"; shift 2 ;;
      *) _rw_die 1 "record-round-report: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "record-round-report: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "record-round-report: --run-id is required"
  [ -n "$gate" ] || _rw_die 1 "record-round-report: --gate is required"
  [ -n "$report" ] || _rw_die 1 "record-round-report: --report is required"
  [ -n "$verdict" ] || _rw_die 1 "record-round-report: --verdict is required"
  case "$verdict" in
    PASSED|FAILED|UNVERIFIED) ;; # valid
    *) _rw_die 1 "record-round-report: --verdict must be PASSED, FAILED or UNVERIFIED; got: $verdict" ;;
  esac

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  _rw_validate_gate "$gate"
  [ -f "$report" ] || _rw_die 1 "record-round-report: report file not found: $report"

  # Store an absolute path so integrity checks work from any CWD.
  case "$report" in
    /*) ;; # already absolute
    *) report="$(CDPATH='' cd -- "$(dirname -- "$report")" >/dev/null && pwd)/$(basename -- "$report")" ;;
  esac

  local report_hash
  report_hash="$(_rw_file_sha256 "$report")" || _rw_die 1 "record-round-report: sha256 failed"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || _rw_die 1 "record-round-report: no register for: $key"
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find the round and check its status.
  export _RW_RUN_ID="$run_id" _RW_GATE="$gate" _RW_RPATH="$report" _RW_RHASH="$report_hash"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || round_status=""
  [ -n "$round_status" ] && [ "$round_status" != "null" ] || \
    _rw_abort_and_die 1 "record-round-report: round not found for run-id: $run_id"
  case "$round_status" in
    open) ;; # allowed
    complete) _rw_abort_and_die 1 "record-round-report: cannot record evidence on a complete round" ;;
    superseded) _rw_abort_and_die 1 "record-round-report: cannot record evidence on a superseded round" ;;
    abandoned) _rw_abort_and_die 1 "record-round-report: cannot record evidence on an abandoned round" ;;
    *) _rw_abort_and_die 1 "record-round-report: unexpected round status: $round_status" ;;
  esac

  local found
  found="$(yq '[.rounds[] | select(.run_id == strenv(_RW_RUN_ID)).selected_gates[] | select(.gate == strenv(_RW_GATE))] | length' "$tmp" 2>/dev/null)" || found="0"
  [ "$found" != "0" ] && [ "$found" != "null" ] || \
    _rw_abort_and_die 1 "record-round-report: gate $gate not found in round $run_id"

  # Cross-round reuse guard: refuse when the report SHA-256 matches evidence
  # already recorded on a selected gate of ANY other round.  The content is
  # compared, not the path: a copy under a later round's name is still the old
  # report, and older projects reused one path for every round.  A carry with an applicability
  # rationale is the sanctioned path for cross-round reuse.
  local _dup_count
  _dup_count="$(yq '[.rounds[] | select(.run_id != strenv(_RW_RUN_ID)).selected_gates[] | select(.report_sha256 == strenv(_RW_RHASH) and .report_sha256 != "" and .report_sha256 != null)] | length' "$tmp")" || _rw_abort_and_die 2 "record-round-report: failed to check cross-round reuse"
  if [ "$_dup_count" != "0" ] && [ "$_dup_count" != "null" ]; then
    _rw_abort_and_die 1 "record-round-report: report already recorded on another round; use a carry with applicability rationale for cross-round reuse"
  fi

  # Store the caller-supplied verdict so count-rounds reads it directly.
  export _RW_RVERDICT="$verdict"

  yq -i '
    (.rounds[] | select(.run_id == strenv(_RW_RUN_ID)).selected_gates[] | select(.gate == strenv(_RW_GATE))).report_path = strenv(_RW_RPATH) |
    (.rounds[] | select(.run_id == strenv(_RW_RUN_ID)).selected_gates[] | select(.gate == strenv(_RW_GATE))).report_sha256 = strenv(_RW_RHASH) |
    (.rounds[] | select(.run_id == strenv(_RW_RUN_ID)).selected_gates[] | select(.gate == strenv(_RW_GATE))).report_verdict = strenv(_RW_RVERDICT)
  ' "$tmp" || _rw_die 1 "record-round-report: yq write failed"

  unset _RW_RUN_ID _RW_GATE _RW_RPATH _RW_RHASH _RW_RVERDICT

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: round-info (read-only)
# ---------------------------------------------------------------------------

# Six canonical register gate names.
_RW_CANONICAL_GATES="code-review qa-tests security-review test-automate test-review performance-review"

# round-info: exit 0 with the round's lines; 1 when no round is recorded (or all
# were abandoned), with the lines that still apply; 2 on every error.
#
# --field <name> prints only that value and then exits 0 also when no round is
# recorded: round_ordinal is 1 then, or the next number after abandoned rounds;
# escalation_state is none. The value is checked, so a caller needs no parsing.
# --report-type <type> goes with --field round_ordinal: when all rounds were
# abandoned and a report with that number already exists, no round is open that
# the report could belong to, so its path is named and nothing is printed.
_rw_cmd_round_info() {
  local out rc field="" report_type="" key="" run_id="" prev="" arg
  for arg in "$@"; do
    case "$prev" in
      --field) field="$arg" ;;
      --report-type) report_type="$arg" ;;
      --story) key="$arg" ;;
      --run-id) run_id="$arg" ;;
    esac
    prev="$arg"
  done

  # The lines are collected first, so an error can never leave part of them.
  set +e
  out="$(set -e; _rw_round_info_lines "$@")"
  rc=$?
  set -e
  case "$rc" in
    0) ;;
    3) rc=1 ;;
    *) exit 2 ;;
  esac
  if [ -z "$field" ]; then
    printf '%s\n' "$out"
    exit "$rc"
  fi
  [ "$rc" -eq 0 ] || [ -z "$run_id" ] || _rw_die 2 "round-info: round not found: $run_id"

  local value
  value="$(printf '%s\n' "$out" | sed -n "s/^$field //p")"
  if [ "$field" = escalation_state ]; then
    [ -n "$value" ] || [ "$rc" -eq 0 ] || value="none"
    [ -n "$value" ] || _rw_die 2 "round-info: no escalation state"
    printf '%s\n' "$value"
    exit 0
  fi

  local all_abandoned=0
  if [ "$rc" -eq 1 ]; then
    if [ -n "$value" ]; then all_abandoned=1; else value=1; fi
  fi
  _rw_require_integer "$value" "round number"
  [ "$value" -ge 1 ] || _rw_die 2 "round-info: no valid round number: $value"
  if [ "$all_abandoned" -eq 1 ] && [ -n "$report_type" ]; then
    local report
    report="$("$SCRIPTS_DIR/resolve-review-report-path.sh" --key "$key" --type "$report_type" --round "$value")" \
      || _rw_die 2 "round-info: cannot tell the report path of round $value"
    [ ! -e "$report" ] || _rw_die 2 "round-info: all recorded rounds were abandoned and $report already exists; keep it under another name, or record a new round, whose report replaces it"
  fi
  printf '%s\n' "$value"
  exit 0
}

# One line per resolved finding of the register, whatever round resolved it:
#   resolved_finding <id> <date> <gate,gate> <reason>
# A register of an older version has no date and no reason.
_rw_resolved_finding_lines() {
  local json lines
  json="$(yq -o=json '[.entries[] | select(.disposition == "resolved")]' "$1" 2>/dev/null)" \
    || _rw_die 2 "round-info: failed to read the resolved findings"
  lines="$(printf '%s' "$json" | jq -r '
    def oneline: tostring | gsub("[\u0000-\u001f\u007f-\u009f\u00ad\u061c\u200b\u200e\u200f\u2028-\u202e\u2060-\u206f\ufeff]+"; " ");
    .[] | "resolved_finding \(.id) \(.resolution.at // "none") "
      + ((.resolution.gates // .originating_gates // []) | if length == 0 then "none" else join(",") end)
      + " \(.resolution.reason // "no reason recorded")" | oneline')" \
    || _rw_die 2 "round-info: failed to read the resolved findings"
  [ -z "$lines" ] || printf '%s\n' "$lines"
}

# The lines of round-info. Exit 3: no round is recorded; 1 or 2: an error.
_rw_round_info_lines() {
  local key="" run_id="" field="" report_type=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --field) [ "$#" -ge 2 ] || _rw_die 1 "--field requires a value"
        case "$2" in
          round_ordinal|escalation_state) field="$2"; shift 2 ;;
          *) _rw_die 1 "round-info: unknown field: $2" ;;
        esac ;;
      --report-type) [ -n "${2:-}" ] || _rw_die 1 "--report-type requires a value"; report_type="$2"; shift 2 ;;
      *) _rw_die 1 "round-info: unknown argument: $1" ;;
    esac
  done
  [ -z "$report_type" ] || [ "$field" = round_ordinal ] \
    || _rw_die 1 "round-info: --report-type needs --field round_ordinal"

  [ -n "$key" ] || _rw_die 1 "round-info: --story is required"
  if [ -n "$run_id" ]; then
    _rw_validate_round_id "$run_id"
  fi

  _rw_validate_key "$key"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  # No register — print six none lines.
  if [ ! -f "$reg_path" ]; then
    local _g
    for _g in $_RW_CANONICAL_GATES; do
      printf 'last_completed_run %s none\n' "$_g"
    done
    exit 3
  fi

  _rw_validate_structure "$reg_path"

  # Check if rounds exist.
  local rounds_len
  rounds_len="$(yq '.rounds | length // 0' "$reg_path" 2>/dev/null)" || _rw_die 2 "round-info: failed to read rounds length"
  if [ "$rounds_len" = "0" ] || [ "$rounds_len" = "null" ]; then
    local _g
    for _g in $_RW_CANONICAL_GATES; do
      printf 'last_completed_run %s none\n' "$_g"
    done
    _rw_resolved_finding_lines "$reg_path"
    exit 3
  fi

  # The number of the round a report written now belongs to: the open round's
  # own number, else the next one, so a finished round keeps its reports.
  # Abandoned rounds count, because their reports are kept too. With --run-id it
  # is the number of that round.
  local round_ordinal
  if [ -n "$run_id" ]; then
    export _RW_RUN_ID="$run_id"
    round_ordinal="$(yq '[.rounds[].run_id] | to_entries | map(select(.value == strenv(_RW_RUN_ID)) | .key + 1) | .[0] // 0' "$reg_path" 2>/dev/null)" || _rw_die 2 "round-info: failed to read the round number"
    unset _RW_RUN_ID
  else
    local _last_status
    _last_status="$(yq '.rounds[-1].status' "$reg_path" 2>/dev/null)" || _rw_die 2 "round-info: failed to read the last round's status"
    _rw_require_integer "$rounds_len" "number of rounds"
    round_ordinal="$rounds_len"
    [ "$_last_status" = "open" ] || round_ordinal=$((rounds_len + 1))
  fi
  _rw_require_integer "$round_ordinal" "round number"

  # Find the target round.
  local target_round_json
  if [ -n "$run_id" ]; then
    export _RW_RUN_ID="$run_id"
    target_round_json="$(yq -o=json '.rounds[] | select(.run_id == strenv(_RW_RUN_ID))' "$reg_path" 2>/dev/null)" || _rw_die 2 "round-info: failed to read round for run-id: $run_id"
    unset _RW_RUN_ID
  else
    # The latest round that is not abandoned. When every round is abandoned
    # the story behaves as if no round had been recorded.
    local _latest_idx
    _latest_idx="$(yq '[.rounds[] | .status] | to_entries | map(select(.value != "abandoned") | .key) | max // -1' "$reg_path" 2>/dev/null)" || _rw_die 2 "round-info: failed to locate latest round"
    if [ -z "$_latest_idx" ] || [ "$_latest_idx" = "-1" ] || [ "$_latest_idx" = "null" ]; then
      printf 'round_ordinal %s\n' "$round_ordinal"
      local _g
      for _g in $_RW_CANONICAL_GATES; do
        printf 'last_completed_run %s none\n' "$_g"
      done
      _rw_resolved_finding_lines "$reg_path"
      exit 3
    fi
    _rw_require_integer "$_latest_idx" "latest round index"
    target_round_json="$(yq -o=json ".rounds[$_latest_idx]" "$reg_path" 2>/dev/null)" || _rw_die 2 "round-info: failed to read latest round"
  fi
  [ -n "$target_round_json" ] && [ "$target_round_json" != "null" ] || _rw_die 1 "round-info: round not found"

  # Print round fields.
  local r_run_id r_status r_sha r_accepted
  r_run_id="$(printf '%s' "$target_round_json" | jq -r '.run_id')" || _rw_die 2 "round-info: jq failed"
  r_status="$(printf '%s' "$target_round_json" | jq -r '.status')" || _rw_die 2 "round-info: jq failed"
  r_sha="$(printf '%s' "$target_round_json" | jq -r '.commit_sha')" || _rw_die 2 "round-info: jq failed"
  r_accepted="$(printf '%s' "$target_round_json" | jq -r '.accepted_version')" || _rw_die 2 "round-info: jq failed"

  # Compute current version from story file.
  local story_file
  story_file="$(_rw_resolve_story_file "$key")" || _rw_die 2 "round-info: could not resolve story file for: $key"
  local current_ver
  current_ver="$(_rw_compute_requirement_version "$story_file")"

  printf 'run_id %s\n' "$r_run_id"
  printf 'status %s\n' "$r_status"
  printf 'round_ordinal %s\n' "$round_ordinal"
  printf 'commit_sha %s\n' "$r_sha"
  printf 'accepted_version %s\n' "$r_accepted"
  printf 'current_version %s\n' "$current_ver"

  # Print brief info.
  local brief_path brief_sha
  brief_path="$(printf '%s' "$target_round_json" | jq -r '.brief.path // "none"')" || brief_path="none"
  brief_sha="$(printf '%s' "$target_round_json" | jq -r '.brief.sha256 // "none"')" || brief_sha="none"
  printf 'brief_path %s\n' "$brief_path"
  printf 'brief_sha256 %s\n' "$brief_sha"

  # Print escalation state when present (consumed by resumed sprint runs).
  local esc_state
  esc_state="$(printf '%s' "$target_round_json" | jq -r '.escalation.state // "none"')" || esc_state="none"
  printf 'escalation_state %s\n' "$esc_state"

  # Compute last_completed_run for each gate.
  local _g
  for _g in $_RW_CANONICAL_GATES; do
    # Find the latest completed gate_runs entry ordered by seq. Runs that
    # belong to an abandoned round are never offered for carry-forward.
    export _RW_GATE="$_g"
    local latest_run_id
    latest_run_id="$(yq '([(.rounds // [])[] | select(.status == "abandoned") | .run_id]) as $ab | [.gate_runs[] | select(.gate == strenv(_RW_GATE) and .outcome == "completed") | select(.run_id as $r | ($ab | map(select(. == $r)) | length) == 0)] | sort_by(.seq // 0) | .[-1].run_id // ""' "$reg_path" 2>/dev/null)" || latest_run_id=""
    unset _RW_GATE

    if [ -z "$latest_run_id" ] || [ "$latest_run_id" = "null" ]; then
      printf 'last_completed_run %s none\n' "$_g"
      continue
    fi

    # Must match the round pattern AND have a recorded report in rounds[].
    if [[ "$latest_run_id" =~ ^round-[0-9]{8}T[0-9]{6}Z-[0-9]+$ ]]; then
      export _RW_CHECK_RID="$latest_run_id" _RW_CHECK_GATE="$_g"
      local has_report
      has_report="$(yq '[.rounds[] | select(.run_id == strenv(_RW_CHECK_RID)).selected_gates[] | select(.gate == strenv(_RW_CHECK_GATE) and .report_path != "")] | length' "$reg_path" 2>/dev/null)" || has_report="0"
      unset _RW_CHECK_RID _RW_CHECK_GATE
      if [ "$has_report" != "0" ] && [ "$has_report" != "null" ]; then
        printf 'last_completed_run %s %s\n' "$_g" "$latest_run_id"
      else
        printf 'last_completed_run %s none\n' "$_g"
      fi
    else
      printf 'last_completed_run %s none\n' "$_g"
    fi
  done
  _rw_resolved_finding_lines "$reg_path"

  exit 0
}

# ---------------------------------------------------------------------------
# Subcommand: complete-round
# ---------------------------------------------------------------------------

_rw_cmd_complete_round() {
  local key="" run_id="" repo="" verdict=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --repo) [ "$#" -ge 2 ] || _rw_die 1 "--repo requires a value"; repo="$2"; shift 2 ;;
      --verdict) [ "$#" -ge 2 ] || _rw_die 1 "--verdict requires a value"; verdict="$2"; shift 2 ;;
      *) _rw_die 1 "complete-round: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "complete-round: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "complete-round: --run-id is required"
  [ -n "$repo" ] || _rw_die 1 "complete-round: --repo is required"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "complete-round: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find the round.
  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || round_status=""
  [ -n "$round_status" ] && [ "$round_status" != "null" ] || \
    _rw_abort_and_die 1 "round not found for run-id: $run_id"

  case "$round_status" in
    superseded) _rw_abort_and_die 1 "cannot complete a superseded round: $run_id" ;;
    abandoned) _rw_abort_and_die 1 "cannot complete an abandoned round: $run_id" ;;
    complete)
      # Idempotent, unless a carried source was abandoned after completion.
      local _cr_ab_errs
      _cr_ab_errs="$(_rw_carry_abandoned_errors "$tmp" "$run_id")" || \
        _rw_abort_and_die 2 "complete-round: failed to read carry chains"
      [ -z "$_cr_ab_errs" ] || \
        _rw_abort_and_die 1 "complete-round: round $run_id carries evidence from an abandoned round; $_cr_ab_errs"
      _rw_abort_and_exit
      ;;
  esac

  # Collect all mismatches into a single errors string so the caller sees
  # every problem in one message.
  local errors=""

  # HEAD check.
  local current_head
  current_head="$(_rw_resolve_code_tree "$repo")"
  local round_sha
  round_sha="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).commit_sha' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "complete-round: failed to read round SHA"
  if [ "$current_head" != "$round_sha" ]; then
    errors="${errors}HEAD ($current_head) does not equal round SHA ($round_sha); "
  fi

  # Requirement version check.
  local story_file
  story_file="$(_rw_resolve_story_file "$key")" || _rw_die 1 "complete-round: could not resolve story file"
  local current_ver
  current_ver="$(_rw_compute_requirement_version "$story_file")"
  local accepted_ver
  accepted_ver="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).accepted_version' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "complete-round: failed to read accepted_version"
  if [ "$current_ver" != "$accepted_ver" ]; then
    errors="${errors}requirement version mismatch: current=$current_ver accepted=$accepted_ver; "
  fi

  # impact_assessment validation.
  local has_impact ia_to_sha="" ia_from_run=""
  has_impact="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).impact_assessment | type' "$tmp" 2>/dev/null)" || has_impact=""
  if [ "$has_impact" = "!!map" ]; then
    ia_to_sha="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).impact_assessment.to_sha' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "complete-round: failed to read impact_assessment.to_sha"
    ia_from_run="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).impact_assessment.from_run' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "complete-round: failed to read impact_assessment.from_run"
    if [ "$ia_to_sha" != "$round_sha" ]; then
      errors="${errors}impact_assessment.to_sha ($ia_to_sha) does not match round SHA ($round_sha); "
    fi
    if [ -n "$ia_from_run" ] && [ "$ia_from_run" != "null" ]; then
      export _RW_FROM_RUN="$ia_from_run"
      local from_exists
      from_exists="$(yq '[.rounds[] | select(.run_id == strenv(_RW_FROM_RUN))] | length' "$tmp" 2>/dev/null)" || from_exists="0"
      unset _RW_FROM_RUN
      if [ "$from_exists" = "0" ] || [ "$from_exists" = "null" ]; then
        errors="${errors}impact_assessment.from_run ($ia_from_run) not found in rounds; "
      fi
    fi
  fi

  # Check predecessor and six-gate requirement.
  local round_idx
  round_idx="$(yq '[.rounds[].run_id] | to_entries | map(select(.value == strenv(_RW_RUN_ID))) | .[0].key' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "complete-round: failed to compute round index"
  _rw_require_integer "$round_idx" "round index"
  if [ "$round_idx" != "0" ] && [ "$round_idx" != "null" ]; then
    local pred_idx=$(( round_idx - 1 ))
    local pred_sha
    pred_sha="$(yq ".rounds[$pred_idx].commit_sha" "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "complete-round: failed to read predecessor commit SHA"
    if [ "$pred_sha" != "$round_sha" ] && [ -n "$pred_sha" ] && [ "$pred_sha" != "null" ]; then
      # Different commit — need impact_assessment and all 6 gates.
      if [ "$has_impact" != "!!map" ]; then
        errors="${errors}impact_assessment required when commit changed from predecessor; "
      fi
      # Verify impact_assessment.from_run references the predecessor.
      local pred_run_id
      pred_run_id="$(yq ".rounds[$pred_idx].run_id" "$tmp" 2>/dev/null)" || pred_run_id=""
      if [ -n "$ia_from_run" ] && [ "$ia_from_run" != "null" ] && [ "$ia_from_run" != "$pred_run_id" ]; then
        errors="${errors}impact_assessment.from_run ($ia_from_run) is not the predecessor ($pred_run_id); "
      fi
      # Check all six gates are accounted for.
      local _g
      for _g in $_RW_CANONICAL_GATES; do
        export _RW_CHECK_GATE="$_g"
        local in_sel in_car
        in_sel="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == strenv(_RW_CHECK_GATE))] | length' "$tmp" 2>/dev/null)" || in_sel="0"
        in_car="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == strenv(_RW_CHECK_GATE))] | length' "$tmp" 2>/dev/null)" || in_car="0"
        unset _RW_CHECK_GATE
        if [ "$in_sel" = "0" ] || [ "$in_sel" = "null" ]; then
          if [ "$in_car" = "0" ] || [ "$in_car" = "null" ]; then
            errors="${errors}gate $_g is neither selected nor carried; "
          fi
        fi
      done
    fi
  fi

  # Check selected and carried gates via the shared helper.
  # _rw_collect_gate_errors exits 2 on yq read failure, which propagates
  # here and aborts the script (set -e + the trap cleans up tmp/lock).
  local gate_errors
  gate_errors="$(_rw_collect_gate_errors "$tmp" "$run_id")"
  errors="${errors}${gate_errors}"

  # Brief check.
  export _RW_RUN_ID="$run_id"
  if ! _rw_check_brief_integrity "$tmp" "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID)))"; then
    errors="${errors}silently widened brief; "
  fi

  if [ -n "$errors" ]; then
    _rw_abort_and_die 1 "complete-round: $errors"
  fi

  # Mark complete and record the composite verdict when provided.
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status = "complete"' "$tmp" || _rw_die 1 "complete-round: yq write failed"
  if [ -n "$verdict" ]; then
    export _RW_VERDICT="$verdict"
    yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).composite_verdict = strenv(_RW_VERDICT)' "$tmp" || _rw_die 1 "complete-round: yq verdict write failed"
    unset _RW_VERDICT
  fi
  unset _RW_RUN_ID

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: assert-round-complete
# ---------------------------------------------------------------------------

_rw_cmd_assert_round_complete() {
  local key=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      *) _rw_die 1 "assert-round-complete: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "assert-round-complete: --story is required"
  _rw_validate_key "$key"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  # No register — legacy.
  if [ ! -f "$reg_path" ]; then
    printf 'no orchestrated round\n'
    exit 0
  fi

  _rw_validate_structure "$reg_path"

  local rounds_len
  rounds_len="$(yq '.rounds | length // 0' "$reg_path" 2>/dev/null)" || _rw_die 2 "assert-round-complete: failed to read rounds length"
  if [ "$rounds_len" = "0" ] || [ "$rounds_len" = "null" ]; then
    printf 'no orchestrated round\n'
    exit 0
  fi

  # Get the latest round that is not abandoned. When every round is
  # abandoned the story behaves as if no round had been recorded.
  local latest_idx
  latest_idx="$(yq '[.rounds[] | .status] | to_entries | map(select(.value != "abandoned") | .key) | max // -1' "$reg_path" 2>/dev/null)" || _rw_die 2 "assert-round-complete: failed to locate latest round"
  if [ -z "$latest_idx" ] || [ "$latest_idx" = "-1" ] || [ "$latest_idx" = "null" ]; then
    printf 'no orchestrated round\n'
    exit 0
  fi
  _rw_require_integer "$latest_idx" "latest round index"

  local latest_status
  latest_status="$(yq ".rounds[$latest_idx].status" "$reg_path" 2>/dev/null)" || _rw_die 2 "assert-round-complete: failed to read latest round status"

  # Brief integrity check (on any status).
  _rw_check_brief_integrity "$reg_path" ".rounds[$latest_idx]" || \
    _rw_die 1 "silently widened brief"

  case "$latest_status" in
    complete)
      # A complete round no longer counts as complete when a carried source
      # was abandoned afterwards. Old evidence is reported, never rewritten.
      local _arc_rid _arc_errs
      _arc_rid="$(yq ".rounds[$latest_idx].run_id" "$reg_path" 2>/dev/null)" || _rw_die 2 "assert-round-complete: failed to read latest run_id"
      _arc_errs="$(_rw_carry_abandoned_errors "$reg_path" "$_arc_rid")" || \
        _rw_die 2 "assert-round-complete: failed to read carry chains"
      [ -z "$_arc_errs" ] || \
        _rw_die 1 "latest round carries evidence from an abandoned round; $_arc_errs"
      exit 0
      ;;
    open)
      # Collect per-gate errors using the same helper that complete-round uses,
      # so the two commands can never disagree about what is incomplete.
      local latest_run_id
      latest_run_id="$(yq ".rounds[$latest_idx].run_id" "$reg_path" 2>/dev/null)" || _rw_die 2 "assert-round-complete: failed to read latest run_id"
      [ -n "$latest_run_id" ] && [ "$latest_run_id" != "null" ] || _rw_die 2 "assert-round-complete: latest round has no run_id"
      local gate_errors
      gate_errors="$(_rw_collect_gate_errors "$reg_path" "$latest_run_id")"
      if [ -n "$gate_errors" ]; then
        _rw_die 1 "latest round is not complete; $gate_errors"
      else
        _rw_die 1 "latest round is not complete"
      fi
      ;;
    superseded) _rw_die 1 "latest round is superseded" ;;
    *) _rw_die 1 "unexpected round status: $latest_status" ;;
  esac
}

# ---------------------------------------------------------------------------
# Subcommand: abandon-round
# ---------------------------------------------------------------------------
# Closes a round that was stopped part-way or whose evidence is obsolete, with
# a recorded reason. An abandoned round accepts no further writes, its
# evidence is never offered for carry-forward, and round readers look past it
# to the latest round that is not abandoned. Allowed from open, complete or
# superseded. Re-running with the same reason is a no-op; a different reason
# is refused.

_rw_cmd_abandon_round() {
  local key="" run_id="" reason="" have_reason=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --reason) [ "$#" -ge 2 ] || _rw_die 1 "--reason requires a value"; reason="$2"; have_reason=1; shift 2 ;;
      *) _rw_die 1 "abandon-round: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "abandon-round: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "abandon-round: --run-id is required"
  [ "$have_reason" -eq 1 ] || _rw_die 1 "abandon-round: --reason is required"
  case "$reason" in
    *$'\n'*|*$'\r'*) _rw_die 1 "abandon-round: --reason must be a single line" ;;
  esac
  [ -n "${reason//[[:space:]]/}" ] || _rw_die 1 "abandon-round: --reason must not be empty"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "abandon-round: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || \
    _rw_abort_and_die 2 "abandon-round: failed to read round status"
  [ -n "$round_status" ] && [ "$round_status" != "null" ] || \
    _rw_abort_and_die 1 "abandon-round: round not found for run-id: $run_id"

  case "$round_status" in
    open|complete|superseded) ;;
    abandoned)
      local prior_reason
      prior_reason="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).abandonment.reason // ""' "$tmp" 2>/dev/null)" || prior_reason=""
      unset _RW_RUN_ID
      if [ "$prior_reason" = "$reason" ]; then
        _rw_abort_and_exit  # Idempotent.
      fi
      _rw_abort_and_die 1 "abandon-round: round $run_id is already abandoned with a different reason"
      ;;
    *) _rw_abort_and_die 1 "abandon-round: unexpected round status: $round_status" ;;
  esac

  export _RW_AB_REASON="$reason" _RW_AB_PRIOR="$round_status"
  export _RW_AB_AT
  _RW_AB_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))) |= (
    .status = "abandoned" |
    .abandonment = {"reason": strenv(_RW_AB_REASON), "at": strenv(_RW_AB_AT), "prior_status": strenv(_RW_AB_PRIOR)}
  )' "$tmp" || _rw_abort_and_die 1 "abandon-round: yq write failed"
  unset _RW_RUN_ID _RW_AB_REASON _RW_AB_PRIOR _RW_AB_AT

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: carry-gate
# ---------------------------------------------------------------------------

# Read a yq count expression, validate as an integer, abort on failure.
# Usage: _rw_cg_count <var_name> <yq_expr> <file> <context>
# Sets the caller-scoped variable named by $1 to the count.
_rw_cg_count() {
  local _var="$1" _expr="$2" _file="$3" _ctx="$4" _val
  _val="$(yq "$_expr" "$_file" 2>/dev/null)" || \
    _rw_abort_and_die 2 "carry-gate: failed to read $_ctx"
  case "$_val" in
    ''|null) _rw_abort_and_die 2 "carry-gate: failed to read $_ctx" ;;
  esac
  case "$_val" in
    *[!0-9]*) _rw_abort_and_die 2 "carry-gate: failed to read $_ctx" ;;
  esac
  printf -v "$_var" '%s' "$_val"
}

_rw_cmd_carry_gate() {
  local key="" run_id="" gate="" from_run="" rationale="" have_rationale=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --gate) [ "$#" -ge 2 ] || _rw_die 1 "--gate requires a value"; gate="$2"; shift 2 ;;
      --from-run) [ "$#" -ge 2 ] || _rw_die 1 "--from-run requires a value"; from_run="$2"; shift 2 ;;
      --rationale) [ "$#" -ge 2 ] || _rw_die 1 "--rationale requires a value"; rationale="$2"; have_rationale=1; shift 2 ;;
      *) _rw_die 1 "carry-gate: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "carry-gate: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "carry-gate: --run-id is required"
  [ -n "$gate" ] || _rw_die 1 "carry-gate: --gate is required"
  [ -n "$from_run" ] || _rw_die 1 "carry-gate: --from-run is required"
  [ "$have_rationale" -eq 1 ] || _rw_die 1 "carry-gate: --rationale is required"
  case "$rationale" in
    *$'\n'*|*$'\r'*) _rw_die 1 "carry-gate: --rationale must be a single line" ;;
  esac
  [ -n "${rationale//[[:space:]]/}" ] || _rw_die 1 "carry-gate: --rationale must not be empty"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  _rw_validate_gate "$gate"
  _rw_validate_round_id "$from_run"

  if [ "$from_run" = "$run_id" ]; then
    _rw_die 1 "carry-gate: --from-run must differ from --run-id"
  fi

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "carry-gate: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Round must exist and be open.
  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || \
    _rw_abort_and_die 2 "carry-gate: failed to read round status"
  if [ -z "$round_status" ] || [ "$round_status" = "null" ]; then
    _rw_abort_and_die 1 "carry-gate: round not found for run-id: $run_id"
  fi
  [ "$round_status" = "open" ] || \
    _rw_abort_and_die 1 "carry-gate: round $run_id is not open (status: $round_status)"

  # Idempotency / conflict for an already-carried gate.
  export _RW_GATE="$gate"
  local existing_car
  _rw_cg_count existing_car \
    '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == strenv(_RW_GATE))] | length' \
    "$tmp" "carried_gates count"
  if [ "$existing_car" != "0" ]; then
    local ex_from ex_rat
    ex_from="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == strenv(_RW_GATE)) | .from_run' "$tmp" 2>/dev/null)" || \
      _rw_abort_and_die 2 "carry-gate: failed to read existing from_run"
    ex_rat="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == strenv(_RW_GATE)) | .applicability_rationale' "$tmp" 2>/dev/null)" || \
      _rw_abort_and_die 2 "carry-gate: failed to read existing rationale"
    if [ "$ex_from" = "$from_run" ] && [ "$ex_rat" = "$rationale" ]; then
      unset _RW_RUN_ID _RW_GATE
      _rw_abort_and_exit  # Idempotent.
    fi
    unset _RW_RUN_ID _RW_GATE
    _rw_abort_and_die 1 "carry-gate: gate $gate is already carried in round $run_id with a different source or rationale"
  fi

  # Gate must be in selected_gates.
  local in_sel
  _rw_cg_count in_sel \
    '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == strenv(_RW_GATE))] | length' \
    "$tmp" "selected_gates count"
  if [ "$in_sel" = "0" ]; then
    unset _RW_RUN_ID _RW_GATE
    _rw_abort_and_die 1 "carry-gate: gate $gate not found in selected gates of round $run_id"
  fi

  # No report recorded yet for this gate in this round (count entries with
  # a non-empty report_path; a failed read is exit 2, never "no report").
  local reported_count
  _rw_cg_count reported_count \
    '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == strenv(_RW_GATE) and .report_path != "" and .report_path != null)] | length' \
    "$tmp" "report_path count"
  if [ "$reported_count" != "0" ]; then
    unset _RW_RUN_ID _RW_GATE
    _rw_abort_and_die 1 "carry-gate: gate $gate already has a report recorded in round $run_id"
  fi

  # No gate run recorded for this gate in this round.
  local gr_count
  _rw_cg_count gr_count \
    '[.gate_runs[] | select(.run_id == strenv(_RW_RUN_ID) and .gate == strenv(_RW_GATE))] | length' \
    "$tmp" "gate_runs count"
  if [ "$gr_count" != "0" ]; then
    unset _RW_RUN_ID _RW_GATE
    _rw_abort_and_die 1 "carry-gate: gate $gate already has a gate run recorded in round $run_id"
  fi

  # Removing gate must not empty selected_gates.
  local other_count
  _rw_cg_count other_count \
    '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate != strenv(_RW_GATE))] | length' \
    "$tmp" "remaining gates count"
  if [ "$other_count" = "0" ]; then
    unset _RW_RUN_ID _RW_GATE
    _rw_abort_and_die 1 "carry-gate: moving gate $gate would leave the round with no selected gate"
  fi

  # Source round must exist.
  export _RW_FROM="$from_run"
  local src_exists
  _rw_cg_count src_exists \
    '[.rounds[] | select(.run_id == strenv(_RW_FROM))] | length' \
    "$tmp" "source round query"
  if [ "$src_exists" = "0" ]; then
    unset _RW_RUN_ID _RW_GATE _RW_FROM
    _rw_abort_and_die 1 "carry-gate: source round $from_run not found"
  fi

  # Source chain must not pass through an abandoned round.
  local ab
  ab="$(_rw_carry_chain_abandoned "$tmp" "$from_run" "$gate")" || \
    _rw_abort_and_die 2 "carry-gate: failed to read carry chain for gate $gate"
  if [ -n "$ab" ]; then
    unset _RW_RUN_ID _RW_GATE _RW_FROM
    _rw_abort_and_die 1 "carry-gate: source chain for gate $gate passes through abandoned round $ab"
  fi

  # Source chain must resolve to a recorded report.
  local _chr_rc=0
  _rw_carry_chain_has_report "$tmp" "$from_run" "$gate" || _chr_rc=$?
  if [ "$_chr_rc" -eq 2 ]; then
    unset _RW_RUN_ID _RW_GATE _RW_FROM
    _rw_abort_and_die 2 "carry-gate: failed to read source chain for gate $gate"
  elif [ "$_chr_rc" -ne 0 ]; then
    unset _RW_RUN_ID _RW_GATE _RW_FROM
    _rw_abort_and_die 1 "carry-gate: source chain for gate $gate does not resolve to a recorded report"
  fi

  # Mutation: move gate from selected to carried.
  yq -i 'del((.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == strenv(_RW_GATE)))' "$tmp" || \
    _rw_abort_and_die 1 "carry-gate: yq delete failed"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates = ((.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates // [])' "$tmp" || \
    _rw_abort_and_die 1 "carry-gate: yq default carried_gates failed"
  export _RW_RAT="$rationale"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates += [{"gate": strenv(_RW_GATE), "from_run": strenv(_RW_FROM), "applicability_rationale": strenv(_RW_RAT)}]' "$tmp" || \
    _rw_abort_and_die 1 "carry-gate: yq append failed"
  unset _RW_RUN_ID _RW_GATE _RW_FROM _RW_RAT

  _rw_commit_register "$tmp" "$reg_path"
}

# Refuse a write to a round that has been abandoned.
# Usage: _rw_refuse_if_abandoned <file> <run-id> <command>
_rw_refuse_if_abandoned() {
  local file="$1" rid="$2" cmd="$3" st
  export _RW_AB_CHECK_RID="$rid"
  # An absent round (a legacy or standalone run) reads as "". A failed read
  # never counts as permission to write.
  st="$(yq '[(.rounds // [])[] | select(.run_id == strenv(_RW_AB_CHECK_RID)) | .status] | .[0] // ""' "$file" 2>/dev/null)" || {
    unset _RW_AB_CHECK_RID
    _rw_abort_and_die 2 "$cmd: failed to read round status for run-id: $rid"
  }
  unset _RW_AB_CHECK_RID
  if [ "$st" = "abandoned" ]; then
    _rw_abort_and_die 1 "$cmd: round $rid is abandoned; start a new round with a new run-id"
  fi
}

# Walk the carry chain for <gate> starting at <from-run> and print the run-id
# of the first abandoned round on it (nothing when the chain has none). The
# walk stops at the round that selected the gate, at an unknown round (other
# checks report that) or after 10 hops. Returns 2 when the register cannot be
# read.
# Usage: _rw_carry_chain_abandoned <file> <from-run> <gate>
_rw_carry_chain_abandoned() {
  local file="$1" hop="$2" gate="$3" hops=0 st sel nxt
  while [ -n "$hop" ] && [ "$hop" != "null" ] && [ "$hops" -lt 10 ]; do
    hops=$((hops + 1))
    export _RW_CC_RUN="$hop" _RW_CC_GATE="$gate"
    st="$(yq '[(.rounds // [])[] | select(.run_id == strenv(_RW_CC_RUN)) | .status] | .[0] // ""' "$file" 2>/dev/null)" || { unset _RW_CC_RUN _RW_CC_GATE; return 2; }
    if [ "$st" = "abandoned" ]; then
      unset _RW_CC_RUN _RW_CC_GATE
      printf '%s' "$hop"
      return 0
    fi
    if [ -z "$st" ] || [ "$st" = "null" ]; then
      unset _RW_CC_RUN _RW_CC_GATE
      return 0
    fi
    sel="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_CC_RUN))).selected_gates[] | select(.gate == strenv(_RW_CC_GATE))] | length' "$file" 2>/dev/null)" || { unset _RW_CC_RUN _RW_CC_GATE; return 2; }
    if [ "$sel" != "0" ] && [ "$sel" != "null" ]; then
      unset _RW_CC_RUN _RW_CC_GATE
      return 0
    fi
    nxt="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_CC_RUN))).carried_gates[] | select(.gate == strenv(_RW_CC_GATE)) | .from_run] | .[0] // ""' "$file" 2>/dev/null)" || { unset _RW_CC_RUN _RW_CC_GATE; return 2; }
    unset _RW_CC_RUN _RW_CC_GATE
    hop="$nxt"
  done
  return 0
}

# Walk the carry chain for <gate> starting at <from-run> and return 0 when the
# chain terminates at a selected gate with a non-empty report_path.  Returns 1
# when the chain breaks (unknown round, gate not found, no report at the
# terminal, or hop limit reached including cycles).  Returns 2 on yq failure
# or when a count read is empty or non-numeric.
# Usage: _rw_carry_chain_has_report <file> <from-run> <gate>
_rw_carry_chain_has_report() {
  local file="$1" hop="$2" gate="$3" hops=0 sel nxt rp_count
  while [ -n "$hop" ] && [ "$hop" != "null" ] && [ "$hops" -lt 10 ]; do
    hops=$((hops + 1))
    export _RW_CC_RUN="$hop" _RW_CC_GATE="$gate"
    # Count entries of this gate in the round's selected_gates.
    sel="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_CC_RUN))).selected_gates[] | select(.gate == strenv(_RW_CC_GATE))] | length' "$file" 2>/dev/null)" || { unset _RW_CC_RUN _RW_CC_GATE; return 2; }
    case "$sel" in ''|null) unset _RW_CC_RUN _RW_CC_GATE; return 2 ;; esac
    case "$sel" in *[!0-9]*) unset _RW_CC_RUN _RW_CC_GATE; return 2 ;; esac
    if [ "$sel" != "0" ]; then
      # Terminal: count entries with a non-empty report_path.
      rp_count="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_CC_RUN))).selected_gates[] | select(.gate == strenv(_RW_CC_GATE) and .report_path != "" and .report_path != null)] | length' "$file" 2>/dev/null)" || { unset _RW_CC_RUN _RW_CC_GATE; return 2; }
      case "$rp_count" in ''|null) unset _RW_CC_RUN _RW_CC_GATE; return 2 ;; esac
      case "$rp_count" in *[!0-9]*) unset _RW_CC_RUN _RW_CC_GATE; return 2 ;; esac
      unset _RW_CC_RUN _RW_CC_GATE
      if [ "$rp_count" != "0" ]; then
        return 0
      fi
      return 1
    fi
    # Check if the gate is carried in this round.
    nxt="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_CC_RUN))).carried_gates[] | select(.gate == strenv(_RW_CC_GATE)) | .from_run] | .[0] // ""' "$file" 2>/dev/null)" || { unset _RW_CC_RUN _RW_CC_GATE; return 2; }
    unset _RW_CC_RUN _RW_CC_GATE
    if [ -z "$nxt" ] || [ "$nxt" = "null" ]; then
      return 1
    fi
    hop="$nxt"
  done
  return 1
}

# Print one error per carried gate of round <run-id> whose carry chain passes
# through an abandoned round (nothing when none does). Returns 2 when the
# register cannot be read.
# Usage: _rw_carry_abandoned_errors <file> <run-id>
_rw_carry_abandoned_errors() {
  local file="$1" rid="$2" n i=0 g from ab errs=""
  export _RW_CA_RID="$rid"
  n="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_CA_RID))).carried_gates[]] | length' "$file" 2>/dev/null)" || { unset _RW_CA_RID; return 2; }
  case "$n" in ''|null) n=0 ;; esac
  case "$n" in *[!0-9]*) unset _RW_CA_RID; return 2 ;; esac
  while [ "$i" -lt "$n" ]; do
    g="$(yq "(.rounds[] | select(.run_id == strenv(_RW_CA_RID))).carried_gates[$i].gate" "$file" 2>/dev/null)" || { unset _RW_CA_RID; return 2; }
    from="$(yq "(.rounds[] | select(.run_id == strenv(_RW_CA_RID))).carried_gates[$i].from_run" "$file" 2>/dev/null)" || { unset _RW_CA_RID; return 2; }
    ab="$(_rw_carry_chain_abandoned "$file" "$from" "$g")" || { unset _RW_CA_RID; return 2; }
    if [ -n "$ab" ]; then
      errs="${errs}carried gate $g: source round $ab is abandoned; "
    fi
    i=$((i + 1))
  done
  unset _RW_CA_RID
  printf '%s' "$errs"
}

# ---------------------------------------------------------------------------
# Subcommand: impact-assessment
# ---------------------------------------------------------------------------

_rw_cmd_impact_assessment() {
  local key="" run_id="" from_run="" repo=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --from-run) [ "$#" -ge 2 ] || _rw_die 1 "--from-run requires a value"; from_run="$2"; shift 2 ;;
      --repo) [ "$#" -ge 2 ] || _rw_die 1 "--repo requires a value"; repo="$2"; shift 2 ;;
      *) _rw_die 1 "impact-assessment: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "impact-assessment: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "impact-assessment: --run-id is required"
  [ -n "$from_run" ] || _rw_die 1 "impact-assessment: --from-run is required"
  [ -n "$repo" ] || _rw_die 1 "impact-assessment: --repo is required"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  _rw_validate_round_id "$from_run"

  # Refuse self-referential impact assessment.
  if [ "$run_id" = "$from_run" ]; then
    _rw_die 1 "impact-assessment: --from-run must differ from --run-id"
  fi

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "impact-assessment: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find current round and verify it is open.
  export _RW_RUN_ID="$run_id"
  local cur_status
  cur_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || cur_status=""
  if [ -z "$cur_status" ] || [ "$cur_status" = "null" ]; then
    _rw_abort_and_die 1 "round not found for run-id: $run_id"
  fi
  if [ "$cur_status" != "open" ]; then
    _rw_abort_and_die 1 "impact-assessment: target round must be open (status: $cur_status)"
  fi

  local new_sha
  new_sha="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).commit_sha' "$tmp" 2>/dev/null)" || _rw_die 1 "impact-assessment: failed to read round SHA"

  # Find previous round.
  export _RW_FROM_RUN="$from_run"
  local from_exists
  from_exists="$(yq '[.rounds[] | select(.run_id == strenv(_RW_FROM_RUN))] | length' "$tmp" 2>/dev/null)" || from_exists="0"
  if [ "$from_exists" = "0" ] || [ "$from_exists" = "null" ]; then
    _rw_abort_and_die 1 "round not found for from-run: $from_run"
  fi

  local old_sha
  old_sha="$(yq '(.rounds[] | select(.run_id == strenv(_RW_FROM_RUN))).commit_sha' "$tmp" 2>/dev/null)" || _rw_die 1 "impact-assessment: failed to read from-run SHA"

  # Verify current HEAD matches.
  local current_head
  current_head="$(_rw_resolve_code_tree "$repo")"
  if [ "$current_head" != "$new_sha" ]; then
    _rw_abort_and_die 1 "HEAD does not match round SHA"
  fi

  # Verify old SHA exists in the repo.
  git -C "$repo" cat-file -t "$old_sha" >/dev/null 2>&1 || \
    _rw_abort_and_die 1 "earlier SHA not found in repo: $old_sha"

  # Compute changed files via NUL-delimited diff + jq.
  local diff_tmp list_json
  _rw_mktemp "diff" diff_tmp
  _rw_mktemp "list.json" list_json
  git -C "$repo" diff -z --name-only "$old_sha" "$new_sha" > "$diff_tmp" || _rw_die 1 "impact-assessment: git diff failed"
  # Note: jq -R replaces filenames that are not valid UTF-8 with U+FFFD.
  jq -Rs 'split("\u0000") | map(select(. != ""))' "$diff_tmp" > "$list_json" || _rw_die 1 "impact-assessment: jq failed"

  export _RW_OLD_SHA="$old_sha" _RW_NEW_SHA="$new_sha" _RW_LIST_JSON="$list_json"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).impact_assessment = {
    "from_run": strenv(_RW_FROM_RUN),
    "from_sha": strenv(_RW_OLD_SHA),
    "to_sha": strenv(_RW_NEW_SHA),
    "changed_files": load(strenv(_RW_LIST_JSON))
  }' "$tmp" || _rw_die 1 "impact-assessment: yq write failed"

  unset _RW_RUN_ID _RW_FROM_RUN _RW_OLD_SHA _RW_NEW_SHA _RW_LIST_JSON

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: record-scope-revision
# ---------------------------------------------------------------------------

_rw_cmd_record_scope_revision() {
  local key="" run_id="" kind="" decision="" followon=""
  local reassess_args=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --kind) [ "$#" -ge 2 ] || _rw_die 1 "--kind requires a value"; kind="$2"; shift 2 ;;
      --decision) [ "$#" -ge 2 ] || _rw_die 1 "--decision requires a value"; decision="$2"; shift 2 ;;
      --reassess) [ "$#" -ge 2 ] || _rw_die 1 "--reassess requires a value"
        reassess_args="${reassess_args:+$reassess_args
}$2"; shift 2 ;;
      --followon) [ "$#" -ge 2 ] || _rw_die 1 "--followon requires a value"; followon="$2"; shift 2 ;;
      *) _rw_die 1 "record-scope-revision: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "record-scope-revision: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "record-scope-revision: --run-id is required"
  [ -n "$kind" ] || _rw_die 1 "record-scope-revision: --kind is required"
  [ -n "$decision" ] || _rw_die 1 "record-scope-revision: empty --decision"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"

  case "$kind" in
    essential_missing_requirement)
      [ -n "$reassess_args" ] || _rw_die 1 "essential_missing_requirement requires at least one --reassess gate"
      ;;
    unrelated_enhancement)
      [ -z "$reassess_args" ] || _rw_die 1 "cannot reassess gates with an unrelated enhancement"
      [ -n "$followon" ] || _rw_die 1 "unrelated_enhancement requires --followon"
      _rw_validate_key "$followon"
      ;;
    *) _rw_die 1 "record-scope-revision: unknown kind: $kind" ;;
  esac

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "record-scope-revision: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find the open round.
  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || round_status=""
  [ "$round_status" = "open" ] || \
    _rw_abort_and_die 1 "record-scope-revision: round $run_id is not open (status: $round_status)"

  # Compute current max seq.
  local max_seq
  max_seq="$(yq '[.gate_runs[].seq // 0] | max // 0' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "record-scope-revision: failed to compute max seq"
  _rw_require_integer "$max_seq" "gate_runs max seq"

  # Derive disposition.
  local disposition="" new_version=""
  case "$kind" in
    essential_missing_requirement)
      disposition="accepted"
      local story_file
      story_file="$(_rw_resolve_story_file "$key")" || _rw_die 1 "record-scope-revision: could not resolve story file"
      new_version="$(_rw_compute_requirement_version "$story_file")"
      # Advance accepted_version.
      export _RW_NEW_VER="$new_version"
      yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).accepted_version = strenv(_RW_NEW_VER)' "$tmp" || _rw_die 1 "record-scope-revision: yq write failed"
      unset _RW_NEW_VER
      ;;
    unrelated_enhancement)
      disposition="filed_as_followon"
      ;;
  esac

  # Validate and process reassessed gates.
  local reassess_json="[]"
  while IFS= read -r rg; do
    [ -n "$rg" ] || continue
    _rw_validate_gate "$rg"
    # Must be in selected or carried.
    export _RW_RG="$rg"
    local in_sel in_car
    in_sel="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == strenv(_RW_RG))] | length' "$tmp" 2>/dev/null)" || in_sel="0"
    in_car="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == strenv(_RW_RG))] | length' "$tmp" 2>/dev/null)" || in_car="0"
    if [ "$in_sel" = "0" ] || [ "$in_sel" = "null" ]; then
      if [ "$in_car" = "0" ] || [ "$in_car" = "null" ]; then
        _rw_abort_and_die 1 "reassessed gate $rg is neither selected nor carried"
      fi
      # Move from carried to selected; remove from carried_gates.
      yq -i 'del((.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == strenv(_RW_RG)))' "$tmp" || _rw_die 1 "record-scope-revision: yq delete failed"
      # Add to selected_gates with reason "reassessed by scope revision".
      export _RW_REASON="reassessed by scope revision"
      yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates += [{"gate": strenv(_RW_RG), "reason": strenv(_RW_REASON), "report_path": "", "report_sha256": ""}]' "$tmp" || _rw_die 1 "record-scope-revision: yq write failed"
      unset _RW_REASON
    fi
    unset _RW_RG
    reassess_json="$(printf '%s' "$reassess_json" | jq --arg g "$rg" '. + [$g]')" || _rw_die 1 "record-scope-revision: jq failed"
  done <<< "$reassess_args"

  # Guard: essential kind must have at least one reassessed gate after parsing.
  if [ "$kind" = "essential_missing_requirement" ] && [ "$reassess_json" = "[]" ]; then
    _rw_abort_and_die 1 "record-scope-revision: reassess list is empty after parsing"
  fi

  # Write scope revision entry.
  local rev_tmp
  _rw_mktemp "rev.json" rev_tmp
  if [ "$kind" = "essential_missing_requirement" ]; then
    jq -n --arg kind "$kind" --arg dec "$decision" --arg nv "$new_version" --arg disp "$disposition" --argjson seq "$max_seq" --argjson rg "$reassess_json" '{kind: $kind, decision: $dec, new_version: $nv, disposition: $disp, seq: $seq, reassessed_gates: $rg}' > "$rev_tmp" || _rw_die 1 "record-scope-revision: jq failed"
  else
    jq -n --arg kind "$kind" --arg dec "$decision" --arg disp "$disposition" --arg fk "$followon" --argjson seq "$max_seq" --argjson rg "$reassess_json" '{kind: $kind, decision: $dec, disposition: $disp, followon_key: $fk, seq: $seq, reassessed_gates: $rg}' > "$rev_tmp" || _rw_die 1 "record-scope-revision: jq failed"
  fi

  export _RW_REV_TMP="$rev_tmp"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).scope_revisions += [load(strenv(_RW_REV_TMP))]' "$tmp" || _rw_die 1 "record-scope-revision: yq write failed"
  unset _RW_REV_TMP _RW_RUN_ID

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: bind-brief
# ---------------------------------------------------------------------------

_rw_cmd_bind_brief() {
  local key="" run_id="" brief=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --brief) [ "$#" -ge 2 ] || _rw_die 1 "--brief requires a value"; brief="$2"; shift 2 ;;
      *) _rw_die 1 "bind-brief: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "bind-brief: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "bind-brief: --run-id is required"
  [ -n "$brief" ] || _rw_die 1 "bind-brief: --brief is required"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  [ -f "$brief" ] || _rw_die 1 "bind-brief: brief file not found: $brief"

  # Store the absolute path so the integrity check works from any CWD.
  # CDPATH= prevents cd from matching against CDPATH entries.
  case "$brief" in
    /*) ;; # already absolute
    *) brief="$(CDPATH='' cd -- "$(dirname -- "$brief")" >/dev/null && pwd)/$(basename -- "$brief")" ;;
  esac

  local brief_hash
  brief_hash="$(_rw_file_sha256 "$brief")" || _rw_die 1 "bind-brief: sha256 failed"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "bind-brief: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "bind-brief: failed to read round status"
  case "$round_status" in
    open|complete) ;;
    superseded) _rw_abort_and_die 1 "cannot bind brief to a superseded round" ;;
    abandoned) _rw_abort_and_die 1 "cannot bind brief to an abandoned round" ;;
    *) _rw_abort_and_die 1 "bind-brief: round not found for run-id: $run_id" ;;
  esac

  # Check existing brief.
  local existing_brief_type
  existing_brief_type="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief | type' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "bind-brief: failed to read existing brief"
  if [ "$existing_brief_type" = "!!map" ]; then
    local ex_path ex_hash
    ex_path="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.path' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "bind-brief: failed to read existing brief path"
    ex_hash="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.sha256' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "bind-brief: failed to read existing brief hash"
    if [ "$ex_path" = "$brief" ] && [ "$ex_hash" = "$brief_hash" ]; then
      _rw_abort_and_exit  # Idempotent re-bind.
    fi
    _rw_abort_and_die 1 "brief already bound; use supersede-brief"
  fi

  # Set brief.
  export _RW_BPATH="$brief" _RW_BHASH="$brief_hash"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief = {"path": strenv(_RW_BPATH), "sha256": strenv(_RW_BHASH), "status": "active", "superseded_by": null, "history": []}' "$tmp" || _rw_die 1 "bind-brief: yq write failed"
  unset _RW_RUN_ID _RW_BPATH _RW_BHASH

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: supersede-brief
# ---------------------------------------------------------------------------

_rw_cmd_supersede_brief() {
  local key="" run_id="" brief="" rationale=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --brief) [ "$#" -ge 2 ] || _rw_die 1 "--brief requires a value"; brief="$2"; shift 2 ;;
      --rationale) [ "$#" -ge 2 ] || _rw_die 1 "--rationale requires a value"; rationale="$2"; shift 2 ;;
      *) _rw_die 1 "supersede-brief: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "supersede-brief: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "supersede-brief: --run-id is required"
  [ -n "$brief" ] || _rw_die 1 "supersede-brief: --brief is required"
  [ -n "$rationale" ] || _rw_die 1 "supersede-brief: empty --rationale"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  [ -f "$brief" ] || _rw_die 1 "supersede-brief: brief file not found: $brief"

  # Store the absolute path so the integrity check works from any CWD.
  # CDPATH= prevents cd from matching against CDPATH entries.
  case "$brief" in
    /*) ;; # already absolute
    *) brief="$(CDPATH='' cd -- "$(dirname -- "$brief")" >/dev/null && pwd)/$(basename -- "$brief")" ;;
  esac

  local brief_hash
  brief_hash="$(_rw_file_sha256 "$brief")" || _rw_die 1 "supersede-brief: sha256 failed"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "supersede-brief: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "supersede-brief: failed to read round status"
  case "$round_status" in
    open|complete) ;;
    superseded) _rw_abort_and_die 1 "cannot supersede brief on a superseded round" ;;
    abandoned) _rw_abort_and_die 1 "cannot supersede brief on an abandoned round" ;;
    *) _rw_abort_and_die 1 "supersede-brief: round not found for run-id: $run_id" ;;
  esac

  # Must have an existing brief.
  local existing_brief_type
  existing_brief_type="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief | type' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "supersede-brief: failed to read existing brief"
  [ "$existing_brief_type" = "!!map" ] || \
    _rw_abort_and_die 1 "supersede-brief: no brief bound to supersede"

  # Preserve old brief in history.
  local old_path old_hash
  old_path="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.path' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "supersede-brief: failed to read existing brief path"
  old_hash="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.sha256' "$tmp" 2>/dev/null)" || _rw_abort_and_die 2 "supersede-brief: failed to read existing brief hash"

  local hist_tmp
  _rw_mktemp "hist.json" hist_tmp
  jq -n --arg p "$old_path" --arg s "$old_hash" --arg sb "$brief" --arg r "$rationale" '{path: $p, sha256: $s, status: "superseded", superseded_by: $sb, rationale: $r}' > "$hist_tmp" || _rw_die 1 "supersede-brief: jq failed"
  export _RW_HIST_TMP="$hist_tmp"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.history += [load(strenv(_RW_HIST_TMP))]' "$tmp" || _rw_die 1 "supersede-brief: yq history write failed"
  unset _RW_HIST_TMP

  # Set new brief.
  export _RW_BPATH="$brief" _RW_BHASH="$brief_hash"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.path = strenv(_RW_BPATH) | (.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.sha256 = strenv(_RW_BHASH) | (.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.status = "active" | (.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).brief.superseded_by = null' "$tmp" || _rw_die 1 "supersede-brief: yq write failed"
  unset _RW_RUN_ID _RW_BPATH _RW_BHASH

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: count-rounds
# ---------------------------------------------------------------------------
# Counts completed non-passing rounds under the register lock.
# Prints: round_count <N>, max_fix_cycles <M>, escalate true|false.

_rw_cmd_count_rounds() {
  local key="" max_cycles="" current_verdict=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --max) [ "$#" -ge 2 ] || _rw_die 1 "--max requires a value"; max_cycles="$2"; shift 2 ;;
      --current-verdict) [ "$#" -ge 2 ] || _rw_die 1 "--current-verdict requires a value"; current_verdict="$2"; shift 2 ;;
      *) _rw_die 1 "count-rounds: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "count-rounds: --story is required"

  # Point-of-use default: when --max is omitted, resolve from project
  # config, falling back to the hardcoded default of 2. This is the
  # SINGLE default site — the review orchestration and doctor both use
  # count-rounds to read the effective cap.
  if [ -z "$max_cycles" ]; then
    if [ -x "$SCRIPTS_DIR/resolve-config.sh" ]; then
      max_cycles="$("$SCRIPTS_DIR/resolve-config.sh" --field review.max_fix_cycles 2>/dev/null)" || max_cycles=""
    fi
    if [ -z "$max_cycles" ]; then
      max_cycles=2
    fi
  fi
  _rw_require_integer "$max_cycles" "max_fix_cycles"

  _rw_validate_key "$key"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  # No register — zero rounds, no escalation.
  if [ ! -f "$reg_path" ]; then
    printf 'round_count 0\n'
    printf 'max_fix_cycles %s\n' "$max_cycles"
    printf 'escalate false\n'
    exit 0
  fi

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  _rw_validate_structure "$reg_path"

  local rounds_len
  rounds_len="$(yq '.rounds | length // 0' "$reg_path" 2>/dev/null)" || rounds_len="0"

  # Read-only count of non-passing rounds at the decision point.
  #
  # complete: non-passing when composite_verdict is not PASSED (fail closed:
  #   absent verdict counts as non-passing).
  # superseded: non-passing unless every selected gate has a report, no
  #   gate_runs entry errored, and every report's Verdict: line is PASSED.
  #   Counts in every other case (fail closed).
  # open: the caller passes --current-verdict FAILED|PASSED for the round
  #   being decided; without it, escalation state and gate evidence are checked.
  # abandoned: counts when any gate ran in the round; not counted when the
  #   round was abandoned before any gate ran.
  local count=0
  if [ "$rounds_len" != "0" ] && [ "$rounds_len" != "null" ]; then
    local idx=0
    while [ "$idx" -lt "$rounds_len" ]; do
      local r_status
      r_status="$(yq ".rounds[$idx].status" "$reg_path" 2>/dev/null)" || r_status=""

      case "$r_status" in
        complete)
          local cv
          cv="$(yq ".rounds[$idx].composite_verdict // \"\"" "$reg_path" 2>/dev/null)" || cv=""
          if [ "$cv" = "PASSED" ]; then
            : # passing
          else
            count=$((count + 1))
          fi
          ;;
        superseded)
          # A superseded round was replaced before completing.  It does NOT
          # count only when every gate (selected AND carried) has a stored
          # PASSED verdict, no gate_runs entry errored, and at least one
          # gate exists.  It counts in every other case (fail closed).
          #
          # Verdicts are read from the report_verdict field stored at
          # record-round-report time — never by re-reading the report file
          # (the canonical report path is overwritten each round).
          local _sup_count=1

          # --- selected gates: stored verdict check ---
          local _sup_glen
          _sup_glen="$(yq ".rounds[$idx].selected_gates | length" "$reg_path" 2>/dev/null)" || _sup_glen="0"
          if [ "$_sup_glen" != "0" ] && [ "$_sup_glen" != "null" ]; then
            local _sup_miss_s
            _sup_miss_s="$(yq "[.rounds[$idx].selected_gates[] | select(.report_path == \"\" or .report_path == null)] | length" "$reg_path" 2>/dev/null)" || _sup_miss_s="0"
            if [ "$_sup_miss_s" = "0" ] || [ "$_sup_miss_s" = "null" ]; then
              export _RW_SUP_RID
              _RW_SUP_RID="$(yq ".rounds[$idx].run_id" "$reg_path" 2>/dev/null)" || _RW_SUP_RID=""
              local _sup_err_s
              _sup_err_s="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_SUP_RID) and .outcome == "errored")] | length' "$reg_path" 2>/dev/null)" || _sup_err_s="0"
              unset _RW_SUP_RID
              if [ "$_sup_err_s" = "0" ] || [ "$_sup_err_s" = "null" ]; then
                # All selected gates have reports and none errored.
                # Read the stored report_verdict for each gate.
                local _sup_all_pass=1
                local _sup_gi=0
                while [ "$_sup_gi" -lt "$_sup_glen" ]; do
                  local _sup_rv
                  _sup_rv="$(yq ".rounds[$idx].selected_gates[$_sup_gi].report_verdict // \"\"" "$reg_path" 2>/dev/null)" || _sup_rv=""
                  if [ "$_sup_rv" != "PASSED" ]; then
                    _sup_all_pass=0; break
                  fi
                  _sup_gi=$((_sup_gi + 1))
                done

                # --- carried gates: resolve through the carry chain ---
                if [ "$_sup_all_pass" -eq 1 ]; then
                  local _sup_clen
                  _sup_clen="$(yq ".rounds[$idx].carried_gates | length" "$reg_path" 2>/dev/null)" || _sup_clen="0"
                  if [ "$_sup_clen" != "0" ] && [ "$_sup_clen" != "null" ]; then
                    local _sup_ci=0
                    while [ "$_sup_ci" -lt "$_sup_clen" ]; do
                      local _sup_cgate _sup_cfrom
                      _sup_cgate="$(yq ".rounds[$idx].carried_gates[$_sup_ci].gate" "$reg_path" 2>/dev/null)" || _sup_cgate=""
                      _sup_cfrom="$(yq ".rounds[$idx].carried_gates[$_sup_ci].from_run" "$reg_path" 2>/dev/null)" || _sup_cfrom=""

                      # Walk the carry chain to find the terminal selected gate.
                      local _sup_hop_run="$_sup_cfrom" _sup_hop_gate="$_sup_cgate"
                      local _sup_hops=0 _sup_visited=":" _sup_resolved=false
                      while [ "$_sup_hops" -lt 10 ]; do
                        case "$_sup_visited" in
                          *":$_sup_hop_run:"*) _sup_all_pass=0; _sup_resolved=true; break ;;
                        esac
                        _sup_visited="${_sup_visited}${_sup_hop_run}:"
                        _sup_hops=$((_sup_hops + 1))

                        export _RW_HOP_RUN="$_sup_hop_run" _RW_HOP_GATE="$_sup_hop_gate"
                        # Evidence from an abandoned round never passes; an
                        # unreadable status fails closed.
                        local _sup_hop_st
                        _sup_hop_st="$(yq '[.rounds[] | select(.run_id == strenv(_RW_HOP_RUN)) | .status] | .[0] // ""' "$reg_path" 2>/dev/null)" || _sup_hop_st="abandoned"
                        if [ "$_sup_hop_st" = "abandoned" ]; then
                          unset _RW_HOP_RUN _RW_HOP_GATE
                          _sup_all_pass=0; _sup_resolved=true; break
                        fi
                        # Check if the gate is a selected gate in the target round.
                        local _sup_in_sel
                        _sup_in_sel="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).selected_gates[] | select(.gate == strenv(_RW_HOP_GATE))] | length' "$reg_path" 2>/dev/null)" || _sup_in_sel="0"
                        if [ "$_sup_in_sel" != "0" ] && [ "$_sup_in_sel" != "null" ]; then
                          # Terminal: read its stored verdict.
                          local _sup_hop_rv
                          _sup_hop_rv="$(yq '(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).selected_gates[] | select(.gate == strenv(_RW_HOP_GATE)) | .report_verdict // ""' "$reg_path" 2>/dev/null)" || _sup_hop_rv=""
                          unset _RW_HOP_RUN _RW_HOP_GATE
                          if [ "$_sup_hop_rv" != "PASSED" ]; then
                            _sup_all_pass=0
                          fi
                          _sup_resolved=true
                          break
                        fi
                        # Check if it is carried further.
                        local _sup_in_car
                        _sup_in_car="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).carried_gates[] | select(.gate == strenv(_RW_HOP_GATE))] | length' "$reg_path" 2>/dev/null)" || _sup_in_car="0"
                        if [ "$_sup_in_car" != "0" ] && [ "$_sup_in_car" != "null" ]; then
                          local _sup_next_hop
                          _sup_next_hop="$(yq '(.rounds[] | select(.run_id == strenv(_RW_HOP_RUN))).carried_gates[] | select(.gate == strenv(_RW_HOP_GATE)) | .from_run' "$reg_path" 2>/dev/null)" || _sup_next_hop=""
                          unset _RW_HOP_RUN _RW_HOP_GATE
                          _sup_hop_run="$_sup_next_hop"
                          continue
                        fi
                        # Gate not found — fail closed.
                        unset _RW_HOP_RUN _RW_HOP_GATE
                        _sup_all_pass=0; _sup_resolved=true; break
                      done
                      if [ "$_sup_resolved" != "true" ]; then
                        # Chain too long — fail closed.
                        _sup_all_pass=0
                      fi
                      if [ "$_sup_all_pass" -eq 0 ]; then break; fi
                      _sup_ci=$((_sup_ci + 1))
                    done
                  fi
                fi

                if [ "$_sup_all_pass" -eq 1 ]; then
                  _sup_count=0
                fi
              fi
            fi
          fi
          count=$((count + _sup_count))
          ;;
        open)
          # The caller passes the composite verdict at the decision point.
          if [ -n "$current_verdict" ]; then
            case "$current_verdict" in
              PASSED|passed) ;; # passing
              *) count=$((count + 1)) ;;
            esac
          else
            # Fallback: gate evidence + escalation state.
            # An open round with an escalation marker was non-passing.
            local esc_st
            esc_st="$(yq ".rounds[$idx].escalation.state // \"\"" "$reg_path" 2>/dev/null)" || esc_st=""
            if [ "$esc_st" = "escalated" ]; then
              count=$((count + 1))
              idx=$((idx + 1)); continue
            fi
            local miss_o
            miss_o="$(yq "[.rounds[$idx].selected_gates[] | select(.report_path == \"\" or .report_path == null)] | length" "$reg_path" 2>/dev/null)" || miss_o="0"
            local err_o
            export _RW_OPEN_RID
            _RW_OPEN_RID="$(yq ".rounds[$idx].run_id" "$reg_path" 2>/dev/null)" || _RW_OPEN_RID=""
            err_o="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_OPEN_RID) and .outcome == "errored")] | length' "$reg_path" 2>/dev/null)" || err_o="0"
            unset _RW_OPEN_RID
            if [ "$miss_o" != "0" ] && [ "$miss_o" != "null" ]; then
              count=$((count + 1))
            elif [ "$err_o" != "0" ] && [ "$err_o" != "null" ]; then
              count=$((count + 1))
            else
              # Halted round: all selected gates have reports, none errored,
              # but the round was never completed (e.g. scope-revision halt).
              # Fail closed: count as non-passing.
              count=$((count + 1))
            fi
          fi
          ;;
        abandoned)
          # An abandoned round counts as a fix cycle when any gate ran in it
          # (a gate_runs entry or a recorded report), whatever its verdicts:
          # abandoning a round never removes a cycle that happened. A round
          # abandoned before any gate ran does not count.
          # Any failure to inspect the round counts it (fail closed).
          export _RW_AB_RID
          _RW_AB_RID="$(yq ".rounds[$idx].run_id" "$reg_path" 2>/dev/null)" || _RW_AB_RID=""
          if [ -z "$_RW_AB_RID" ] || [ "$_RW_AB_RID" = "null" ]; then
            unset _RW_AB_RID
            count=$((count + 1))
            idx=$((idx + 1)); continue
          fi
          local _ab_runs _ab_reports
          _ab_runs="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_AB_RID))] | length' "$reg_path" 2>/dev/null)" || _ab_runs="1"
          _ab_reports="$(yq "[.rounds[$idx].selected_gates[] | select(.report_path != \"\" and .report_path != null)] | length" "$reg_path" 2>/dev/null)" || _ab_reports="1"
          unset _RW_AB_RID
          if { [ "$_ab_runs" != "0" ] && [ "$_ab_runs" != "null" ]; } || \
             { [ "$_ab_reports" != "0" ] && [ "$_ab_reports" != "null" ]; }; then
            count=$((count + 1))
          fi
          ;;
        # Any other status (e.g. unknown): not counted.
      esac
      idx=$((idx + 1))
    done
  fi

  release_lock 8 2>/dev/null || true
  _RW_CLEANUP_FD=""

  printf 'round_count %s\n' "$count"
  printf 'max_fix_cycles %s\n' "$max_cycles"

  # A passing round at the decision point stops the counter and never
  # escalates, regardless of the historical round count.
  case "$current_verdict" in
    PASSED|passed)
      printf 'escalate false\n'
      exit 0
      ;;
  esac

  if [ "$count" -ge "$max_cycles" ]; then
    printf 'escalate true\n'
  else
    printf 'escalate false\n'
  fi

  exit 0
}

# ---------------------------------------------------------------------------
# Subcommand: record-escalation
# ---------------------------------------------------------------------------
# Records escalation state on the current round before the user is asked.

_rw_cmd_record_escalation() {
  local key="" run_id="" round_count="" max_cycles=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --round-count) [ "$#" -ge 2 ] || _rw_die 1 "--round-count requires a value"; round_count="$2"; shift 2 ;;
      --max-cycles) [ "$#" -ge 2 ] || _rw_die 1 "--max-cycles requires a value"; max_cycles="$2"; shift 2 ;;
      *) _rw_die 1 "record-escalation: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "record-escalation: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "record-escalation: --run-id is required"
  [ -n "$round_count" ] || _rw_die 1 "record-escalation: --round-count is required"
  [ -n "$max_cycles" ] || _rw_die 1 "record-escalation: --max-cycles is required"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  _rw_require_integer "$round_count" "round_count"
  _rw_require_integer "$max_cycles" "max_cycles"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "record-escalation: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Verify the round exists and is open.
  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || round_status=""
  [ -n "$round_status" ] && [ "$round_status" != "null" ] || \
    _rw_abort_and_die 1 "record-escalation: round not found for run-id: $run_id"
  [ "$round_status" != "abandoned" ] || \
    _rw_abort_and_die 1 "record-escalation: round $run_id is abandoned"

  # Write escalation state.
  local ts
  ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
  export _RW_ESC_STATE="escalated" _RW_ESC_TS="$ts"
  yq -i "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).escalation.state = strenv(_RW_ESC_STATE)" "$tmp" || _rw_die 1 "record-escalation: yq write failed"
  yq -i "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).escalation.round_count = ${round_count}" "$tmp" || _rw_die 1 "record-escalation: yq write failed"
  yq -i "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).escalation.max_cycles = ${max_cycles}" "$tmp" || _rw_die 1 "record-escalation: yq write failed"
  yq -i "(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).escalation.timestamp = strenv(_RW_ESC_TS)" "$tmp" || _rw_die 1 "record-escalation: yq write failed"
  unset _RW_ESC_STATE _RW_ESC_TS _RW_RUN_ID

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: resolve-escalation
# ---------------------------------------------------------------------------
# Resolves the escalation state on the current round after the user picks a
# choice (accept, descope or one-more-cycle). Sets escalation.state to
# "resolved:<choice>" so a resumed run does not re-present the choices.

_rw_cmd_resolve_escalation() {
  local key="" run_id="" choice=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --choice) [ "$#" -ge 2 ] || _rw_die 1 "--choice requires a value"; choice="$2"; shift 2 ;;
      *) _rw_die 1 "resolve-escalation: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "resolve-escalation: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "resolve-escalation: --run-id is required"
  [ -n "$choice" ] || _rw_die 1 "resolve-escalation: --choice is required"

  case "$choice" in
    accept|descope|one-more-cycle) ;;
    *) _rw_die 1 "resolve-escalation: --choice must be accept, descope or one-more-cycle" ;;
  esac

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "resolve-escalation: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  _rw_refuse_if_abandoned "$tmp" "$run_id" "resolve-escalation"

  # Verify the round exists and has an escalation marker.
  export _RW_RUN_ID="$run_id"
  local esc_state
  esc_state="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).escalation.state // ""' "$tmp" 2>/dev/null)" || esc_state=""
  if [ "$esc_state" != "escalated" ]; then
    _rw_abort_and_die 1 "resolve-escalation: round $run_id is not in escalated state (state: ${esc_state:-none})"
  fi

  # Resolve the escalation.
  export _RW_ESC_RESOLVED="resolved:${choice}"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).escalation.state = strenv(_RW_ESC_RESOLVED)' "$tmp" || _rw_die 1 "resolve-escalation: yq write failed"
  unset _RW_ESC_RESOLVED _RW_RUN_ID

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: sign-off-finding
# ---------------------------------------------------------------------------
# Records a critical-security sign-off on a finding entry.
# All six fields are required; an incomplete record is rejected.
# Values are passed through strenv() to prevent injection.

_rw_cmd_sign_off_finding() {
  local key="" finding_id="" risk_accepted_by="" owasp_category="" impact="" round="" timestamp=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --finding-id) [ "$#" -ge 2 ] || _rw_die 1 "--finding-id requires a value"; finding_id="$2"; shift 2 ;;
      --risk-accepted-by) [ "$#" -ge 2 ] || _rw_die 1 "--risk-accepted-by requires a value"; risk_accepted_by="$2"; shift 2 ;;
      --owasp-category) [ "$#" -ge 2 ] || _rw_die 1 "--owasp-category requires a value"; owasp_category="$2"; shift 2 ;;
      --impact) [ "$#" -ge 2 ] || _rw_die 1 "--impact requires a value"; impact="$2"; shift 2 ;;
      --round) [ "$#" -ge 2 ] || _rw_die 1 "--round requires a value"; round="$2"; shift 2 ;;
      --timestamp) [ "$#" -ge 2 ] || _rw_die 1 "--timestamp requires a value"; timestamp="$2"; shift 2 ;;
      *) _rw_die 1 "sign-off-finding: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "sign-off-finding: --story is required"
  [ -n "$finding_id" ] || _rw_die 1 "sign-off-finding: --finding-id is required"
  [ -n "$risk_accepted_by" ] || _rw_die 1 "sign-off-finding: --risk-accepted-by is required"
  [ -n "$owasp_category" ] || _rw_die 1 "sign-off-finding: --owasp-category is required"
  [ -n "$impact" ] || _rw_die 1 "sign-off-finding: --impact is required"
  [ -n "$round" ] || _rw_die 1 "sign-off-finding: --round is required"
  [ -n "$timestamp" ] || _rw_die 1 "sign-off-finding: --timestamp is required"

  _rw_validate_key "$key"
  _rw_require_integer "$round" "round"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "sign-off-finding: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find the entry by id.
  export _RW_FIND_ID="$finding_id"
  local entry_idx
  entry_idx="$(yq '[.entries[].id] | to_entries | map(select(.value == strenv(_RW_FIND_ID))) | .[0].key // -1' "$tmp" 2>/dev/null)" || entry_idx="-1"
  unset _RW_FIND_ID

  if [ "$entry_idx" = "-1" ] || [ "$entry_idx" = "null" ]; then
    _rw_abort_and_die 1 "sign-off-finding: finding not found: $finding_id"
  fi

  # Write sign-off record. All values via strenv() to prevent injection.
  export _RW_SO_ACCEPTED_BY="$risk_accepted_by" \
         _RW_SO_OWASP="$owasp_category" \
         _RW_SO_IMPACT="$impact" \
         _RW_SO_FINDING_ID="$finding_id" \
         _RW_SO_TIMESTAMP="$timestamp"

  yq -i ".entries[$entry_idx].sign_off.risk_accepted_by = strenv(_RW_SO_ACCEPTED_BY)" "$tmp" || _rw_die 1 "sign-off-finding: yq write failed"
  yq -i ".entries[$entry_idx].sign_off.owasp_category = strenv(_RW_SO_OWASP)" "$tmp" || _rw_die 1 "sign-off-finding: yq write failed"
  yq -i ".entries[$entry_idx].sign_off.impact = strenv(_RW_SO_IMPACT)" "$tmp" || _rw_die 1 "sign-off-finding: yq write failed"
  yq -i ".entries[$entry_idx].sign_off.finding_id = strenv(_RW_SO_FINDING_ID)" "$tmp" || _rw_die 1 "sign-off-finding: yq write failed"
  yq -i ".entries[$entry_idx].sign_off.round = ${round}" "$tmp" || _rw_die 1 "sign-off-finding: yq write failed"
  yq -i ".entries[$entry_idx].sign_off.timestamp = strenv(_RW_SO_TIMESTAMP)" "$tmp" || _rw_die 1 "sign-off-finding: yq write failed"

  unset _RW_SO_ACCEPTED_BY _RW_SO_OWASP _RW_SO_IMPACT _RW_SO_FINDING_ID _RW_SO_TIMESTAMP

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: record-accept-override
# ---------------------------------------------------------------------------
# Records an accept-override decision on the current round.
# Accept does NOT move the story past the review gate.

_rw_cmd_record_accept_override() {
  local key="" run_id="" decision="" user="" round="" timestamp="" signed_off_findings=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --run-id) [ "$#" -ge 2 ] || _rw_die 1 "--run-id requires a value"; run_id="$2"; shift 2 ;;
      --decision) [ "$#" -ge 2 ] || _rw_die 1 "--decision requires a value"; decision="$2"; shift 2 ;;
      --user) [ "$#" -ge 2 ] || _rw_die 1 "--user requires a value"; user="$2"; shift 2 ;;
      --round) [ "$#" -ge 2 ] || _rw_die 1 "--round requires a value"; round="$2"; shift 2 ;;
      --timestamp) [ "$#" -ge 2 ] || _rw_die 1 "--timestamp requires a value"; timestamp="$2"; shift 2 ;;
      --signed-off-findings) [ "$#" -ge 2 ] || _rw_die 1 "--signed-off-findings requires a value"; signed_off_findings="$2"; shift 2 ;;
      *) _rw_die 1 "record-accept-override: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ] || _rw_die 1 "record-accept-override: --story is required"
  [ -n "$run_id" ] || _rw_die 1 "record-accept-override: --run-id is required"
  [ -n "$decision" ] || _rw_die 1 "record-accept-override: --decision is required"
  [ -n "$user" ] || _rw_die 1 "record-accept-override: --user is required"
  [ -n "$round" ] || _rw_die 1 "record-accept-override: --round is required"
  [ -n "$timestamp" ] || _rw_die 1 "record-accept-override: --timestamp is required"

  _rw_validate_key "$key"
  _rw_validate_round_id "$run_id"
  _rw_require_integer "$round" "round"

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  [ -f "$reg_path" ] || { release_lock 8; _RW_CLEANUP_FD=""; _rw_die 1 "record-accept-override: no register for: $key"; }
  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Verify the round exists.
  export _RW_RUN_ID="$run_id"
  local round_status
  round_status="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).status' "$tmp" 2>/dev/null)" || round_status=""
  [ -n "$round_status" ] && [ "$round_status" != "null" ] || \
    _rw_abort_and_die 1 "record-accept-override: round not found for run-id: $run_id"
  [ "$round_status" != "abandoned" ] || \
    _rw_abort_and_die 1 "record-accept-override: round $run_id is abandoned"

  # --- Security carve-out: fail closed ---
  # Block accept while any unresolved critical security finding (disposition
  # other than "resolved") lacks a complete sign-off, or the current round's
  # security gate has no completed report.
  local _ao_crit_count
  _ao_crit_count="$(yq '[.entries[] | select(.severity == "critical" and .disposition != "resolved" and (.gate_ratings[] | .gate == "security-review"))] | length' "$tmp" 2>/dev/null)" || \
    _rw_abort_and_die 1 "record-accept-override: cannot read entries (fail closed)"

  if [ "$_ao_crit_count" != "0" ] && [ "$_ao_crit_count" != "null" ]; then
    # Check each unresolved critical security finding for a complete sign-off.
    local _ao_unresolved=0 _ao_blocking_ids=""
    local _ao_idx=0
    while [ "$_ao_idx" -lt "$_ao_crit_count" ]; do
      local _ao_fid _ao_disp _ao_so_user _ao_so_owasp _ao_so_impact _ao_so_fid _ao_so_round _ao_so_ts
      _ao_fid="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].id" "$tmp" 2>/dev/null)" || _ao_fid=""
      _ao_so_user="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].sign_off.risk_accepted_by // \"\"" "$tmp" 2>/dev/null)" || _ao_so_user=""
      _ao_so_owasp="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].sign_off.owasp_category // \"\"" "$tmp" 2>/dev/null)" || _ao_so_owasp=""
      _ao_so_impact="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].sign_off.impact // \"\"" "$tmp" 2>/dev/null)" || _ao_so_impact=""
      _ao_so_fid="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].sign_off.finding_id // \"\"" "$tmp" 2>/dev/null)" || _ao_so_fid=""
      _ao_so_round="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].sign_off.round // \"\"" "$tmp" 2>/dev/null)" || _ao_so_round=""
      _ao_so_ts="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].sign_off.timestamp // \"\"" "$tmp" 2>/dev/null)" || _ao_so_ts=""

      # All six fields must be non-empty for a complete sign-off.
      if [ -z "$_ao_so_user" ] || [ "$_ao_so_user" = "null" ] || \
         [ -z "$_ao_so_owasp" ] || [ "$_ao_so_owasp" = "null" ] || \
         [ -z "$_ao_so_impact" ] || [ "$_ao_so_impact" = "null" ] || \
         [ -z "$_ao_so_fid" ] || [ "$_ao_so_fid" = "null" ] || \
         [ -z "$_ao_so_round" ] || [ "$_ao_so_round" = "null" ] || \
         [ -z "$_ao_so_ts" ] || [ "$_ao_so_ts" = "null" ]; then
        _ao_unresolved=$((_ao_unresolved + 1))
        _ao_blocking_ids="${_ao_blocking_ids}${_ao_fid} "
      else
        # Also check the reviewer's OWASP category on the gate_rating —
        # an unknown/empty category means the reviewer didn't classify the
        # finding, so accept stays blocked.
        local _ao_gr_owasp
        _ao_gr_owasp="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].gate_ratings[] | select(.gate == \"security-review\") | .owasp_category // \"\"" "$tmp" 2>/dev/null)" || _ao_gr_owasp=""
        if [ -z "$_ao_gr_owasp" ] || [ "$_ao_gr_owasp" = "null" ] || [ "$_ao_gr_owasp" = "unknown" ]; then
          _ao_unresolved=$((_ao_unresolved + 1))
          _ao_blocking_ids="${_ao_blocking_ids}${_ao_fid} "
        else
          # Check the reviewer's impact classification on the entry —
          # a missing/unknown impact means the reviewer didn't classify the
          # finding's impact, so accept stays blocked (same rule as category).
          local _ao_entry_impact
          _ao_entry_impact="$(yq "[.entries[] | select(.severity == \"critical\" and .disposition != \"resolved\" and (.gate_ratings[] | .gate == \"security-review\"))] | .[$_ao_idx].impact // \"\"" "$tmp" 2>/dev/null)" || _ao_entry_impact=""
          if [ -z "$_ao_entry_impact" ] || [ "$_ao_entry_impact" = "null" ] || [ "$_ao_entry_impact" = "unknown" ]; then
            _ao_unresolved=$((_ao_unresolved + 1))
            _ao_blocking_ids="${_ao_blocking_ids}${_ao_fid} "
          fi
        fi
      fi
      _ao_idx=$((_ao_idx + 1))
    done

    if [ "$_ao_unresolved" -gt 0 ]; then
      _rw_abort_and_die 1 "record-accept-override: blocked — ${_ao_unresolved} unresolved critical security finding(s): ${_ao_blocking_ids% }"
    fi
  fi

  # Require a completed security assessment for the round (fail closed).
  # Check selected gates first, then carried gates. Block if neither has
  # a completed security-review report.
  local _ao_sec_report=""
  local _ao_sec_in_selected
  _ao_sec_in_selected="$(yq '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == "security-review")] | length' "$tmp" 2>/dev/null)" || _ao_sec_in_selected="0"
  if [ "$_ao_sec_in_selected" != "0" ] && [ "$_ao_sec_in_selected" != "null" ]; then
    # Check the gate_runs outcome — an errored run is not a completed assessment
    # even if a partial report_path was recorded (crash after writing the file).
    local _ao_sec_outcome
    _ao_sec_outcome="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_RUN_ID) and .gate == "security-review" and .outcome == "completed")] | length' "$tmp" 2>/dev/null)" || _ao_sec_outcome="0"
    if [ "$_ao_sec_outcome" != "0" ] && [ "$_ao_sec_outcome" != "null" ]; then
      _ao_sec_report="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.gate == "security-review") | .report_path // ""' "$tmp" 2>/dev/null)" || _ao_sec_report=""
    fi
  fi
  if [ -z "$_ao_sec_report" ] || [ "$_ao_sec_report" = "null" ]; then
    # Check carried gates: follow the carry chain to the source round's
    # selected_gates for the security-review report.
    # Follow the full carry chain to the terminal round.
    local _ao_hop_run
    _ao_hop_run="$(yq '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).carried_gates[] | select(.gate == "security-review") | .from_run // ""' "$tmp" 2>/dev/null)" || _ao_hop_run=""
    local _ao_found_report=""
    local _ao_hops=0
    while [ -n "$_ao_hop_run" ] && [ "$_ao_hop_run" != "null" ] && [ "$_ao_hops" -lt 10 ]; do
      export _RW_FROM_RUN="$_ao_hop_run"
      # Check if this round has security-review as a selected gate with a report.
      local _ao_sel_report
      _ao_sel_report="$(yq '(.rounds[] | select(.run_id == strenv(_RW_FROM_RUN))).selected_gates[] | select(.gate == "security-review") | .report_path // ""' "$tmp" 2>/dev/null)" || _ao_sel_report=""
      if [ -n "$_ao_sel_report" ] && [ "$_ao_sel_report" != "null" ]; then
        # Also check the gate_runs outcome at the terminal round.
        local _ao_hop_outcome
        _ao_hop_outcome="$(yq '[.gate_runs[] | select(.run_id == strenv(_RW_FROM_RUN) and .gate == "security-review" and .outcome == "completed")] | length' "$tmp" 2>/dev/null)" || _ao_hop_outcome="0"
        if [ "$_ao_hop_outcome" != "0" ] && [ "$_ao_hop_outcome" != "null" ]; then
          _ao_found_report="$_ao_sel_report"
        fi
        unset _RW_FROM_RUN
        break
      fi
      # Follow another hop.
      local _ao_next_hop
      _ao_next_hop="$(yq '(.rounds[] | select(.run_id == strenv(_RW_FROM_RUN))).carried_gates[] | select(.gate == "security-review") | .from_run // ""' "$tmp" 2>/dev/null)" || _ao_next_hop=""
      unset _RW_FROM_RUN
      _ao_hop_run="$_ao_next_hop"
      _ao_hops=$((_ao_hops + 1))
    done
    if [ -z "$_ao_found_report" ]; then
      _rw_abort_and_die 1 "record-accept-override: blocked — security gate has no completed report (fail closed)"
    fi
  fi

  # Validate --signed-off-findings: each must exist as a critical security
  # finding with a complete sign-off.
  local sof_json="[]"
  if [ -n "$signed_off_findings" ]; then
    local IFS=','
    local _sof_id
    for _sof_id in $signed_off_findings; do
      # Verify the id exists as a critical security finding.
      export _RW_CHECK_SOF_ID="$_sof_id"
      local _sof_exists
      _sof_exists="$(yq '[.entries[] | select(.id == strenv(_RW_CHECK_SOF_ID) and .severity == "critical" and (.gate_ratings[] | .gate == "security-review"))] | length' "$tmp" 2>/dev/null)" || _sof_exists="0"
      if [ "$_sof_exists" = "0" ] || [ "$_sof_exists" = "null" ]; then
        unset _RW_CHECK_SOF_ID
        _rw_abort_and_die 1 "record-accept-override: signed-off finding $_sof_id is not a critical security finding"
      fi
      # Verify it has a complete sign-off.
      local _sof_so
      _sof_so="$(yq '[.entries[] | select(.id == strenv(_RW_CHECK_SOF_ID)) | .sign_off | select(.risk_accepted_by != null and .risk_accepted_by != "" and .owasp_category != null and .owasp_category != "" and .impact != null and .impact != "" and .finding_id != null and .finding_id != "" and .round != null and .timestamp != null and .timestamp != "")] | length' "$tmp" 2>/dev/null)" || _sof_so="0"
      unset _RW_CHECK_SOF_ID
      if [ "$_sof_so" = "0" ] || [ "$_sof_so" = "null" ]; then
        _rw_abort_and_die 1 "record-accept-override: signed-off finding $_sof_id does not have a complete sign-off record"
      fi
      sof_json="$(printf '%s' "$sof_json" | jq --arg id "$_sof_id" '. + [$id]')" || _rw_abort_and_die 1 "record-accept-override: jq failed building signed-off array"
    done
  fi

  # Read the failing gates from the round's selected gates.
  local failing_json
  failing_json="$(yq -o=json '[(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).selected_gates[] | select(.report_path == "" or .report_path == null) | .gate]' "$tmp" 2>/dev/null)" || failing_json="[]"

  # Write accept override via a JSON tmp file loaded by yq.
  local ao_tmp
  _rw_mktemp "accept-override.json" ao_tmp
  jq -n \
    --arg dec "$decision" \
    --arg usr "$user" \
    --argjson rnd "$round" \
    --arg ts "$timestamp" \
    --argjson sof "$sof_json" \
    --argjson fg "$failing_json" \
    '{decision: $dec, user: $usr, round: $rnd, timestamp: $ts, signed_off_findings: $sof, failing_gates: $fg}' \
    > "$ao_tmp" || _rw_abort_and_die 1 "record-accept-override: jq failed"

  export _RW_AO_TMP="$ao_tmp"
  yq -i '(.rounds[] | select(.run_id == strenv(_RW_RUN_ID))).accept_override = load(strenv(_RW_AO_TMP))' "$tmp" || _rw_die 1 "record-accept-override: yq write failed"
  unset _RW_AO_TMP _RW_RUN_ID

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Subcommand: link-rule
# ---------------------------------------------------------------------------

_rw_cmd_link_rule() {
  local key="" entry_id="" rule_id=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --story) [ "$#" -ge 2 ] || _rw_die 1 "--story requires a value"; key="$2"; shift 2 ;;
      --id)    [ "$#" -ge 2 ] || _rw_die 1 "--id requires a value"; entry_id="$2"; shift 2 ;;
      --rule)  [ "$#" -ge 2 ] || _rw_die 1 "--rule requires a value"; rule_id="$2"; shift 2 ;;
      *) _rw_die 1 "link-rule: unknown argument: $1" ;;
    esac
  done

  [ -n "$key" ]      || _rw_die 1 "link-rule: --story is required"
  [ -n "$entry_id" ] || _rw_die 1 "link-rule: --id is required"
  [ -n "$rule_id" ]  || _rw_die 1 "link-rule: --rule is required"

  _rw_validate_key "$key"

  # Validate rule-id is a valid slug (lowercase alphanumeric with hyphens).
  case "$rule_id" in
    [a-z0-9]*) ;;
    *) _rw_die 1 "link-rule: --rule must be a valid slug (lowercase alphanumeric, hyphens only): $rule_id" ;;
  esac
  local _lr_stripped
  _lr_stripped="$(printf '%s' "$rule_id" | tr -d 'a-z0-9-')"
  if [ -n "$_lr_stripped" ]; then
    _rw_die 1 "link-rule: --rule must be a valid slug (lowercase alphanumeric, hyphens only): $rule_id"
  fi

  # Validate rule-id exists as a direct child directory in a rule library.
  local _lr_scripts_dir="$SCRIPTS_DIR"
  local _lr_shipped_lib="$_lr_scripts_dir/lint-rules"
  local _lr_custom_dir="${GAIA_CUSTOM_DIR:-}"
  if [ -z "$_lr_custom_dir" ]; then
    local _lr_project_root="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-$(pwd)}}}"
    _lr_custom_dir="${_lr_project_root}/.gaia/custom"
  fi
  local _lr_project_lib="$_lr_custom_dir/lint-rules"
  local rule_found=false
  [ -d "$_lr_shipped_lib/$rule_id" ] && rule_found=true
  [ -d "$_lr_project_lib/$rule_id" ] && rule_found=true
  if [ "$rule_found" = "false" ]; then
    _rw_die 1 "link-rule: rule '$rule_id' not found in shipped or project library"
  fi

  local reg_path
  reg_path="$(_rw_resolve_path "$key")"

  if [ ! -f "$reg_path" ]; then
    _rw_die 1 "link-rule: no register found for story $key"
  fi

  # Acquire lock.
  acquire_lock "${reg_path}.lock" 15 8
  _RW_CLEANUP_FD="8"

  _rw_validate_structure "$reg_path"

  local tmp
  tmp="$(_rw_atomic_start "$reg_path")"
  _RW_CLEANUP_TMP="$tmp"

  # Find the entry by id.
  local idx
  idx="$(_rw_find_entry_idx "$tmp" "id" "$entry_id")"
  if [ "$idx" = "-1" ] || [ "$idx" = "null" ]; then
    _rw_abort_and_die 1 "link-rule: entry '$entry_id' not found in register"
  fi

  # Append rule to the entry's regression_rules list (create if absent).
  export _RW_LINK_RULE="$rule_id"
  # Ensure the array exists.
  local arr_type
  arr_type="$(yq ".entries[$idx].regression_rules | type" "$tmp" 2>/dev/null)" || arr_type=""  # lint-pack:allow spliced-yq-jq
  if [ "$arr_type" != "!!seq" ]; then
    yq -i ".entries[$idx].regression_rules = []" "$tmp"  # lint-pack:allow spliced-yq-jq
  fi
  # Avoid duplicates.
  local already
  already="$(yq ".entries[$idx].regression_rules[] | select(. == strenv(_RW_LINK_RULE))" "$tmp" 2>/dev/null)" || already=""  # lint-pack:allow spliced-yq-jq
  if [ -z "$already" ]; then
    yq -i ".entries[$idx].regression_rules += [strenv(_RW_LINK_RULE)]" "$tmp"  # lint-pack:allow spliced-yq-jq
  fi
  unset _RW_LINK_RULE

  _rw_commit_register "$tmp" "$reg_path"
}

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------

_rw_usage() {
  cat <<'EOF'
register-write.sh — sole writer for the shared findings register

Usage:
  register-write.sh add --story <key> --defect <text> --type <type> --severity <sev>
      --gate <gate> [--evidence <text>] [--impact <text>] [--reproduction <text>]
      [--owasp-category <cat>] [--material] [--blocking --blocking-rationale <text>]
      [--requirement-or-risk <text>] [--dedup-key <key>] [--pattern-class <slug>]
  register-write.sh merge --story <key> --source-id <RF-n> --target-id <RF-n>
  register-write.sh resolve-severity --story <key> --id <RF-n>
      --severity <sev> --blocking <true|false> --rationale <text>
  register-write.sh set-disposition --story <key> --id <RF-n>
      --disposition <open|resolved|triage> [--owner <name>] [--priority <p>]
      [--reason <text>]   (required for resolved, one line, at most 500 characters)
  register-write.sh triage-nonblocking --story <key> --run-id <id>
  register-write.sh findings-rows --story <key> --run-id <id>
  register-write.sh record-run --story <key> --run-id <id> --gate <gate>
      --outcome <completed|errored>
  register-write.sh gate-status --story <key> --run-id <id> --gate <gate>
  register-write.sh record-round --story <key> --run-id <id> --repo <path>
      --gate <name>=<reason> ... [--carry <name>=<run-id>:<rationale> ...]
  register-write.sh record-round-report --story <key> --run-id <id>
      --gate <name> --report <path> --verdict <PASSED|FAILED|UNVERIFIED>
  register-write.sh round-info --story <key> [--run-id <id>]
      [--field <round_ordinal|escalation_state>] [--report-type <type>]
  register-write.sh complete-round --story <key> --run-id <id> --repo <path>
      [--verdict <PASSED|FAILED>]
  register-write.sh assert-round-complete --story <key>
  register-write.sh abandon-round --story <key> --run-id <id> --reason <text>
  register-write.sh carry-gate --story <key> --run-id <id> --gate <name>
      --from-run <source-run-id> --rationale <text>
  register-write.sh impact-assessment --story <key> --run-id <id>
      --from-run <old-run-id> --repo <path>
  register-write.sh record-scope-revision --story <key> --run-id <id>
      --kind <essential_missing_requirement|unrelated_enhancement>
      --decision <text> [--reassess <gate>...] [--followon <key>]
  register-write.sh bind-brief --story <key> --run-id <id> --brief <path>
  register-write.sh supersede-brief --story <key> --run-id <id>
      --brief <new-path> --rationale <text>
  register-write.sh count-rounds --story <key> [--max <N>]
      [--current-verdict <PASSED|FAILED>]
  register-write.sh record-escalation --story <key> --run-id <id>
      --round-count <N> --max-cycles <M>
  register-write.sh resolve-escalation --story <key> --run-id <id>
      --choice <accept|descope|one-more-cycle>
  register-write.sh sign-off-finding --story <key> --finding-id <RF-n>
      --risk-accepted-by <user> --owasp-category <cat> --impact <text>
      --round <N> --timestamp <iso>
  register-write.sh link-rule --story <key> --id <RF-n> --rule <rule-id>
  register-write.sh record-accept-override --story <key> --run-id <id>
      --decision <text> --user <name> --round <N> --timestamp <iso>
      [--signed-off-findings <id1,id2,...>]
  register-write.sh --help

Exit codes: 0 success, 1 caller error, 2 malformed register.
EOF
}

# ---------------------------------------------------------------------------
# Main dispatch
# ---------------------------------------------------------------------------

_rw_require_tool yq
_rw_require_tool jq

case "${1:-}" in
  add) shift; _rw_cmd_add "$@" ;;
  merge) shift; _rw_cmd_merge "$@" ;;
  resolve-severity) shift; _rw_cmd_resolve_severity "$@" ;;
  set-disposition) shift; _rw_cmd_set_disposition "$@" ;;
  triage-nonblocking) shift; _rw_cmd_triage_nonblocking "$@" ;;
  findings-rows) shift; _rw_cmd_findings_rows "$@" ;;
  record-run) shift; _rw_cmd_record_run "$@" ;;
  gate-status) shift; _rw_cmd_gate_status "$@" ;;
  record-round) shift; _rw_cmd_record_round "$@" ;;
  record-round-report) shift; _rw_cmd_record_round_report "$@" ;;
  round-info) shift; _rw_cmd_round_info "$@" ;;
  complete-round) shift; _rw_cmd_complete_round "$@" ;;
  assert-round-complete) shift; _rw_cmd_assert_round_complete "$@" ;;
  abandon-round) shift; _rw_cmd_abandon_round "$@" ;;
  carry-gate) shift; _rw_cmd_carry_gate "$@" ;;
  impact-assessment) shift; _rw_cmd_impact_assessment "$@" ;;
  record-scope-revision) shift; _rw_cmd_record_scope_revision "$@" ;;
  bind-brief) shift; _rw_cmd_bind_brief "$@" ;;
  supersede-brief) shift; _rw_cmd_supersede_brief "$@" ;;
  count-rounds) shift; _rw_cmd_count_rounds "$@" ;;
  record-escalation) shift; _rw_cmd_record_escalation "$@" ;;
  resolve-escalation) shift; _rw_cmd_resolve_escalation "$@" ;;
  sign-off-finding) shift; _rw_cmd_sign_off_finding "$@" ;;
  record-accept-override) shift; _rw_cmd_record_accept_override "$@" ;;
  link-rule) shift; _rw_cmd_link_rule "$@" ;;
  -h|--help) _rw_usage; exit 0 ;;
  "") _rw_die 1 "missing subcommand; use --help" ;;
  *) _rw_die 1 "unknown subcommand: $1" ;;
esac
