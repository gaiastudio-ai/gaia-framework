#!/usr/bin/env bash
# activate-story-sprint.sh — deterministic Step 2a sprint activation.
#
# Resolves the story's own per-sprint state file via sprint-state.sh and,
# when the sprint is planned, activates it via sprint-state.sh transition.
# Updates .last-activated-sprint and the compatibility proxy on success.
#
# Usage:
#   activate-story-sprint.sh --story-file <story_file>
#
# Exit codes:
#   0 — sprint activated, already active, or no sprint binding (no-op)
#   1 — activation failed (missing file, cap reached, transition error)

set -euo pipefail
LC_ALL=C; export LC_ALL

SCRIPT_NAME="activate-story-sprint.sh"

# Resolve the directory this script lives in.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# sprint-state.sh is a sibling of the scripts/ directory at the plugin level.
SPRINT_STATE_SH="${SCRIPT_DIR}/../../../scripts/sprint-state.sh"

# --- Argument parsing ---

story_file=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --story-file) story_file="${2:-}"; shift 2 ;;
    *) printf '%s: unknown argument: %s\n' "$SCRIPT_NAME" "$1" >&2; exit 1 ;;
  esac
done

[ -n "$story_file" ] || { printf '%s: --story-file is required\n' "$SCRIPT_NAME" >&2; exit 1; }
[ -f "$story_file" ] || { printf '%s: story file not found: %s\n' "$SCRIPT_NAME" "$story_file" >&2; exit 1; }

# --- Read sprint_id from story frontmatter ---

sprint_id=""
sprint_id="$(awk '
  /^---[[:space:]]*$/ { fm++; next }
  fm == 1 && /^sprint_id:[[:space:]]*/ {
    sub(/^sprint_id:[[:space:]]*/, "")
    gsub(/^["'\'']+|["'\'']+$/, "")
    sub(/[[:space:]]+$/, "")
    print
    exit
  }
  fm >= 2 { exit }
' "$story_file")"

# Null, empty or missing sprint_id: silent no-op (backlog dev).
case "${sprint_id:-}" in
  ""|null|"~") exit 0 ;;
esac

# --- Resolve the per-sprint state file ---

resolved_file=""
resolved_file="$(bash "$SPRINT_STATE_SH" resolve-file --sprint "$sprint_id")" || {
  rc=$?
  printf '%s: cannot resolve state file for sprint %s (exit code %d)\n' \
    "$SCRIPT_NAME" "$sprint_id" "$rc" >&2
  exit "$rc"
}

if [ ! -f "$resolved_file" ]; then
  printf '%s: per-sprint file does not exist for sprint %s: %s\n' \
    "$SCRIPT_NAME" "$sprint_id" "$resolved_file" >&2
  exit 1
fi

# --- Read status and sprint_id from resolved file ---

file_sprint_id=""
file_sprint_id="$(awk '/^sprint_id:[[:space:]]*/{sub(/^sprint_id:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$resolved_file")"

# In single-sprint mode, resolve-file returns the single file. If its
# sprint_id does not match the story's, warn and exit 0 (boundary case).
if [ -n "$file_sprint_id" ] && [ "$file_sprint_id" != "$sprint_id" ]; then
  printf '%s: resolved file sprint_id (%s) does not match story sprint_id (%s); skipping\n' \
    "$SCRIPT_NAME" "$file_sprint_id" "$sprint_id" >&2
  exit 0
fi

sprint_status=""
sprint_status="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$resolved_file")"

# --- Decision based on current sprint status ---

case "$sprint_status" in
  planned)
    # --- Test-only barrier seam (production-inert) ---
    if [ -n "${GAIA_TEST_BARRIER_SEND:-}" ] && [ -n "${GAIA_TEST_BARRIER_RECV:-}" ] \
       && [ -p "${GAIA_TEST_BARRIER_SEND}" ] && [ -p "${GAIA_TEST_BARRIER_RECV}" ]; then
      printf x > "$GAIA_TEST_BARRIER_SEND" &
      _barrier_bg=$!
      # Open the receive FIFO read-write on fd 3 so the open itself does
      # not block waiting for a writer (bash 3.2 compatible).
      if ! eval 'exec 3<>"$GAIA_TEST_BARRIER_RECV"'; then
        kill "$_barrier_bg" 2>/dev/null || true
        wait "$_barrier_bg" 2>/dev/null || true
        printf 'barrier: failed to open receive FIFO on fd 3\n' >&2
        exit 1
      fi
      _b=""
      if ! IFS= read -r -n 1 -t 10 -u 3 _b || [ "$_b" != "x" ]; then
        exec 3>&-
        kill "$_barrier_bg" 2>/dev/null || true
        wait "$_barrier_bg" 2>/dev/null || true
        printf 'barrier timeout: partner did not arrive within 10s\n' >&2
        exit 1
      fi
      exec 3>&-
      if ! wait "$_barrier_bg"; then
        printf 'barrier: sender failed\n' >&2
        exit 1
      fi
    fi

    # Attempt planned -> active transition.
    trans_output=""
    trans_rc=0
    trans_output="$(bash "$SPRINT_STATE_SH" transition --sprint "$sprint_id" --to active 2>&1)" || trans_rc=$?

    if [ "$trans_rc" -eq 0 ]; then
      printf 'auto-activated sprint %s: planned → active\n' "$sprint_id"
      exit 0
    fi

    # Transition failed. Check for concurrent-loser pattern: the error
    # contains the illegal-transition anchor AND a fresh read shows active.
    if printf '%s' "$trans_output" | grep -q 'illegal sprint-level transition'; then
      # Re-read the resolved file to confirm the sprint is now active.
      fresh_status=""
      fresh_status="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$resolved_file")"
      if [ "$fresh_status" = "active" ]; then
        # Concurrent loser: another process already activated this sprint.
        exit 0
      fi
    fi

    # Any other failure: propagate the error.
    printf '%s: sprint activation failed for %s: %s\n' \
      "$SCRIPT_NAME" "$sprint_id" "$trans_output" >&2
    exit "$trans_rc"
    ;;

  active)
    # Already active: silent no-op.
    exit 0
    ;;

  review|correction|closed)
    # Warn and exit 0: Step 2a does not reactivate from these states.
    printf '%s: sprint %s is %s; skipping activation\n' \
      "$SCRIPT_NAME" "$sprint_id" "$sprint_status"
    exit 0
    ;;

  *)
    # Unknown status: warn and exit 0.
    printf '%s: sprint %s has unexpected status %s; skipping activation\n' \
      "$SCRIPT_NAME" "$sprint_id" "$sprint_status"
    exit 0
    ;;
esac
