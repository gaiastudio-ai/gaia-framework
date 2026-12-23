#!/usr/bin/env bash
# set-story-sprint.sh — sanctioned setter for a story's `sprint_id` frontmatter.
#
# Story `status` has a sanctioned writer (transition-story-status.sh),
# but `sprint_id` did not — sprint planning had to hand-edit story frontmatter,
# which conflicts with the "no direct frontmatter edits" hygiene rule and is the
# field that `sprint-state.sh inject`'s drift guard READS (frontmatter sprint_id
# MUST equal yaml sprint_id before inject succeeds). This helper is the single
# sanctioned way to set it.
#
# Scope: rewrites ONLY the `sprint_id:` scalar in the story-file frontmatter
# (inserts it after `status:` if absent), atomically (tmp + mv) under the shared
# story-status flock so it serialises against transition-story-status.sh. It does
# NOT touch sprint-status.yaml (that surface is owned by sprint-state.sh inject)
# or the story `status` (owned by transition-story-status.sh).
#
# Usage:
#   set-story-sprint.sh <story_key> --sprint <sprint-id|null>
#   set-story-sprint.sh --help
#
# Exit codes:
#   0 — sprint_id set (or already equal — idempotent no-op)
#   1 — usage / arg error
#   2 — story file not found / unresolvable
#   6 — lock contention (no story-status lock within the wait limit)
#
# Config:
#   GAIA_SPRINT_LOCK_TIMEOUT — seconds to wait for the story-status lock, a
#                              whole number from 1 to 600, default 60 (the same
#                              setting as the sprint-status lock wait)

set -euo pipefail
LC_ALL=C
export LC_ALL

# Canonical state-tree root.
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-}}}"

SCRIPT_NAME="set-story-sprint.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# shellcheck source=lib/acquire-lock.sh
. "${SCRIPT_DIR}/lib/acquire-lock.sh"

err() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die() { err "$*"; exit "${2:-1}"; }

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  cat <<'USAGE'
set-story-sprint.sh — set a story's sprint_id frontmatter field (sanctioned writer)

Usage:
  set-story-sprint.sh <story_key> --sprint <sprint-id|null>

Sets the `sprint_id:` scalar in the story-file frontmatter under the shared
story-status flock. Use `--sprint null` to clear (roll a story back to backlog).
Does NOT touch sprint-status.yaml (owned by sprint-state.sh inject) or `status:`
(owned by transition-story-status.sh).
USAGE
  exit 0
fi

STORY_KEY=""
SPRINT_ID="__UNSET__"
while [ $# -gt 0 ]; do
  case "$1" in
    --sprint) [ $# -ge 2 ] || die "--sprint requires a value"; SPRINT_ID="$2"; shift 2 ;;
    -h|--help) exit 0 ;;
    -*) die "unknown argument: $1" ;;
    *) [ -z "$STORY_KEY" ] || die "unexpected extra argument: $1"; STORY_KEY="$1"; shift ;;
  esac
done

[ -n "$STORY_KEY" ] || die "usage: set-story-sprint.sh <story_key> --sprint <sprint-id|null>"
[ "$SPRINT_ID" != "__UNSET__" ] || die "--sprint <sprint-id|null> is required"

# Resolve the story file via the shared layout-aware resolver
# (tier-0 new layout, legacy nested, legacy flat).
RESOLVER="$SCRIPT_DIR/resolve-story-file.sh"
[ -x "$RESOLVER" ] || die "resolver missing or non-executable: $RESOLVER"
STORY_FILE="$("$RESOLVER" "$STORY_KEY")" || die "story file not found for key '$STORY_KEY'" 2
[ -f "$STORY_FILE" ] || die "resolved story file does not exist: $STORY_FILE" 2

# Normalise the value: bareword `null` is written unquoted; any other value is
# quoted. Mirrors the story-template convention (sprint_id: null | "sprint-N").
if [ "$SPRINT_ID" = "null" ]; then
  NEW_LINE='sprint_id: null'
else
  NEW_LINE="sprint_id: \"${SPRINT_ID}\""
fi

# Shared lock: serialise against transition-story-status.sh (same lock path).
MEMORY_PATH="${MEMORY_PATH:-${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/memory}"
STORY_STATUS_LOCK="${STORY_STATUS_LOCK:-${MEMORY_PATH}/.story-status.lock}"

# How long to wait for the story-status lock, in seconds. A transition keeps
# it while its sprint-state.sh reconcile child queues for the sprint-status
# lock, so this wait must not be shorter than that one.
# Same setting, range, default and warning as in sprint-state.sh; keep the
# scripts in step.
_STORY_LOCK_WAIT=60
case "${GAIA_SPRINT_LOCK_TIMEOUT:-}" in
  '') ;;
  [1-9]|[1-9][0-9]|[1-5][0-9][0-9]|600) _STORY_LOCK_WAIT="$GAIA_SPRINT_LOCK_TIMEOUT" ;;
  *)
    printf "%s: warning: ignoring GAIA_SPRINT_LOCK_TIMEOUT='%s' (want a whole number from 1 to 600); using %s\n" \
      "$SCRIPT_NAME" "$GAIA_SPRINT_LOCK_TIMEOUT" "$_STORY_LOCK_WAIT" >&2
    ;;
esac

# Without flock, the lock helper clears the lock of a dead process once it is
# older than 3 times the wait, and at least 60 seconds. Pin the 60 seconds, so
# that a longer wait does not also delay recovery after a crash. A live holder
# is never cleared, whatever its age.
: "${GAIA_LOCK_REAP_SECONDS:=60}"

# Merged cleanup: lock release + tempfile removal. Idempotent.
# tmp may be unset if the EXIT trap fires before mktemp — use ${tmp:-}.
_sss_cleanup() {
  release_lock 200 2>/dev/null || true
  # No post-release sentinel: leaving an empty file at the lock path is
  # unsafe when other processes may lack flock (fail-closed reaper rule).
  rm -f "${tmp:-}" 2>/dev/null || true
}

mkdir -p "$(dirname "$STORY_STATUS_LOCK")"
if ! acquire_lock "$STORY_STATUS_LOCK" "$_STORY_LOCK_WAIT" 200; then
  die "lock contention on '$STORY_STATUS_LOCK' (${_STORY_LOCK_WAIT}s timeout) — retry shortly" 6
fi

# Install the releasing trap on the very next line after a successful
# acquire. Any exit in between — the mktemp below fails on an unwritable
# story directory or a full filesystem, and `set -e` exits — would otherwise
# leave a PID-bearing lock file behind that the reaper declines to clear
# until it ages past the 60s floor. The window must be zero statements wide.
trap '_sss_cleanup' EXIT

# Rewrite (or insert) the sprint_id line inside the frontmatter block only.
# awk state machine: fm=0 before first ---, fm=1 inside, fm=2 after close.
tmp="$(mktemp "${STORY_FILE}.XXXXXX")"
awk -v newline="$NEW_LINE" '
  BEGIN { fm = 0; done = 0 }
  /^---[[:space:]]*$/ {
    if (fm == 0) { fm = 1; print; next }
    if (fm == 1) {
      # closing frontmatter fence: if we never saw a sprint_id line, insert one
      # just before the close so the field always exists after this runs.
      if (!done) { print newline; done = 1 }
      fm = 2; print; next
    }
  }
  fm == 1 && /^sprint_id:[[:space:]]*/ && !done {
    print newline; done = 1; next
  }
  { print }
' "$STORY_FILE" > "$tmp"

# Sanity: the result must still have a frontmatter block + the new line.
grep -q "^${NEW_LINE}$" "$tmp" || die "rewrite produced no sprint_id line — aborting (story file unchanged)"

mv "$tmp" "$STORY_FILE"
_sss_cleanup
trap - EXIT
printf '%s: %s sprint_id set to %s\n' "$SCRIPT_NAME" "$STORY_KEY" "$SPRINT_ID"
