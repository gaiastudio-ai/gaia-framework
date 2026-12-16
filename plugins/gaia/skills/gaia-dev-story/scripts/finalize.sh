#!/usr/bin/env bash
# finalize.sh — gaia-dev-story skill finalize
#
# Mechanical copy of the reference implementation.
# Only WORKFLOW_NAME and SCRIPT_NAME differ.
#
# Responsibilities:
#   1. Write a checkpoint via the shared checkpoint.sh foundation script
#   2. Emit a lifecycle event via lifecycle-event.sh
#
# Exit codes:
#   0 — finalize succeeded
#   1 — checkpoint write or lifecycle event emission failed

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="gaia-dev-story/finalize.sh"
WORKFLOW_NAME="gaia-dev-story"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_SCRIPTS_DIR="$(cd "$SCRIPT_DIR/../../../scripts" && pwd)"

CHECKPOINT="$PLUGIN_SCRIPTS_DIR/checkpoint.sh"
LIFECYCLE_EVENT="$PLUGIN_SCRIPTS_DIR/lifecycle-event.sh"
VERIFY_PUSH="$PLUGIN_SCRIPTS_DIR/verify-push.sh"

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die() { log "$*"; exit 1; }

# ---------- 0. Verify push ----------
# Assert the feature branch is published on origin BEFORE we write the
# checkpoint or emit the lifecycle event. A silent push failure must not be
# allowed to leave the local branch unpublished while finalize claims success.
#
# The push step only runs when the promotion-chain guard reports a configured
# chain (PRESENT). When the guard reports ABSENT, or the repository has no
# remote to push to, nothing was pushed, so there is nothing to verify: skip
# the check instead of querying a remote that does not exist.
PROMOTION_GUARD="$SCRIPT_DIR/promotion-chain-guard.sh"
PUSH_REMOTE="${GAIA_VERIFY_PUSH_REMOTE:-origin}"
SKIP_PUSH_REASON=""
if [ -x "$PROMOTION_GUARD" ]; then
  guard_out="$( (cd "${PROJECT_PATH:-.}" && "$PROMOTION_GUARD") 2>/dev/null || true)"
  case "$guard_out" in
    PRESENT:*) ;;
    *) SKIP_PUSH_REASON="no promotion chain configured, so no push was made" ;;
  esac
fi
if [ -z "$SKIP_PUSH_REASON" ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1 \
   && ! git remote get-url "$PUSH_REMOTE" >/dev/null 2>&1; then
  SKIP_PUSH_REASON="repository has no '$PUSH_REMOTE' remote, so no push was made"
fi

if [ -n "$SKIP_PUSH_REASON" ]; then
  log "push verification skipped for $WORKFLOW_NAME ($SKIP_PUSH_REASON)"
elif [ -x "$VERIFY_PUSH" ]; then
  if ! "$VERIFY_PUSH"; then
    die "push verification failed — refusing to finalize $WORKFLOW_NAME (see verify-push.sh output above)"
  fi
  log "push verification passed for $WORKFLOW_NAME"
else
  log "verify-push.sh not found at $VERIFY_PUSH — skipping push verification (non-fatal)"
fi

# ---------- 1. Write checkpoint ----------
if [ -x "$CHECKPOINT" ]; then
  if ! "$CHECKPOINT" write --workflow "$WORKFLOW_NAME" --step 14 >/dev/null 2>&1; then
    die "checkpoint.sh write failed for $WORKFLOW_NAME"
  fi
  log "checkpoint written for $WORKFLOW_NAME"
else
  log "checkpoint.sh not found at $CHECKPOINT — skipping checkpoint write (non-fatal)"
fi

# ---------- 2. Emit lifecycle event ----------
if [ -x "$LIFECYCLE_EVENT" ]; then
  if ! "$LIFECYCLE_EVENT" --type workflow_complete --workflow "$WORKFLOW_NAME" >/dev/null 2>&1; then
    die "lifecycle-event.sh emit failed for $WORKFLOW_NAME"
  fi
  log "lifecycle event emitted for $WORKFLOW_NAME"
else
  log "lifecycle-event.sh not found at $LIFECYCLE_EVENT — skipping event emission (non-fatal)"
fi

log "finalize complete for $WORKFLOW_NAME"
exit 0
