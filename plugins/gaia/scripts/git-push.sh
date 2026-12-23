#!/usr/bin/env bash
# git-push.sh — shared push helper for GAIA dev/automation skills.
#
# Purpose:
#   Push the current branch to `origin` with retry logic for transient
#   errors.  Classifies push failures into five buckets and applies the
#   appropriate retry strategy.  Fails LOUDLY (non-zero exit) on auth /
#   permission / permanent-rejection errors — never silent.
#
# Usage:
#   git-push.sh [<remote>]
#
# Arguments:
#   <remote> — optional. The remote to push to. Defaults to "origin".
#
# Environment:
#   PROJECT_PATH — optional. The git working directory (defaults to .).
#                  Entered before any git operation, so the push acts on the
#                  repository named here rather than the caller's directory.
#                  The default keeps existing callers byte-identical.
#   GAIA_GIT_PUSH_BACKOFF — optional. Seconds to sleep between the first
#                            and second push attempt on a network retry.
#                            Default 5, maximum 30. Tests set this to 0.
#   GAIA_GIT_PUSH_MAX_RETRIES — optional. Maximum number of retry attempts
#                                after a transient remote rejection (see 2c
#                                below).  Default 3, maximum 5.
#   GAIA_GIT_PUSH_BACKOFF_BASE — optional. Base seconds for exponential
#                                 backoff on those retries.  Delay per retry
#                                 is BASE * 2^(attempt-1) (e.g. 2 -> 2/4/8).
#                                 Default 2, maximum 30.
#     All three must be non-negative integers.  An invalid value, or one above
#     the maximum, is refused before any push.  Leading zeros are read as base
#     10 (e.g. 08 -> 8).  An empty value counts as not set.  With the last two
#     at their maximums the delays add up to 930 seconds.  Outside a git work
#     tree the script skips (exit 0) without checking them.
#   GIT_PUSH_MAX_RETRIES, GIT_PUSH_BACKOFF_BASE — older names of the last two
#     variables above, still accepted with the same limits.  The GAIA_ name
#     wins when both are set.
#
# Behavior:
#   1. Refuse to push if HEAD is on a protected branch (main / staging).
#      Delegates to lib/dev-story-security-invariants.sh::assert_branch_not_protected
#      when available; falls back to an inline check otherwise.
#   2. Run `git push -u <remote> <current-branch>`.
#      - Exit 0 on success.
#      - On non-zero exit, classify the error (applied in this order):
#          a. Auth / permission ("Authentication failed", "Permission denied",
#             "Permission to <repo> denied") -> exit non-zero immediately.
#          b. Permanent rejection — any [remote rejected] whose reason text
#             contains "hook declined" or "protected branch", a branch name
#             that conflicts with an existing one (feat/x/y when feat/x
#             exists), or a mixed output with any permanent reason -> exit
#             non-zero immediately.
#          c. Transient rejection — [remote rejected] with NO permanent
#             reason, where the remote gave up without a cause or the ref
#             was locked or changed during the push:
#               (failed)
#               (failed to update ref) / (failed to update refs)
#               (cannot lock ref ...)
#               (reference already exists), (reference does not exist),
#               (incorrect old value provided) — newer git, which also
#               reports a held lock as "reference already exists"
#             A name conflict prints "(failed to update ref)" too, so the
#             remote's detail lines decide: every "cannot lock ref" line, and
#             for "(failed to update ref)" every remote error line, must name
#             a known temporary cause. An unknown cause is not retried; no
#             detail line at all is. The reason must end the line (trailing
#             whitespace aside), so a ref name containing "(failed)" does not
#             count as a reason.
#             -> retry up to GAIA_GIT_PUSH_MAX_RETRIES times with bounded
#             exponential backoff (BASE * 2^(n-1) seconds).
#             Each retry's output is re-classified in the same order
#             (auth -> permanent -> transient -> other rejection -> network
#             -> catch-all). A permanent, unknown or unclassified error on any
#             attempt fails immediately; a network error uses up one of the
#             remaining retries, like another transient rejection.
#          d. Any other rejection — a "! [rejected]" or "! [remote rejected]"
#             line with a reason not listed above -> exit non-zero
#             immediately, even when the output also contains one of the
#             network indicators below.
#          e. Network indicators ("Could not resolve host", "Operation timed
#             out", "Connection timed out", "Connection refused", "Network is
#             unreachable", "TLS handshake") on the first attempt -> sleep
#             $GAIA_GIT_PUSH_BACKOFF then retry ONCE.
#          f. Catch-all — any other error -> exit non-zero immediately.
#
# Exit codes:
#   0 — push succeeded
#   1 — push failed (auth, perm, permanent rejection, exhausted retries,
#       two consecutive net errors, unknown rejection, or unclassified
#       error), or a retry variable was refused

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="gaia/git-push.sh"
log()  { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die()  { log "$*"; exit "${2:-1}"; }

REMOTE="${1:-origin}"

# _read_knob <default> <max> <name> [<older-name>]
#
# Sets KNOB_VALUE from the first of the named variables that is non-empty, else
# the default. Dies, naming the variable that was set, when the value is not a
# non-negative integer or is above the maximum. Control characters are shown
# as "?", so a line break in the value cannot add a line to the output.
_read_knob() {
  local default="$1" max="$2" name="$3" older="${4:-}" val="${!3:-}"
  if [ -z "$val" ] && [ -n "$older" ] && [ -n "${!older:-}" ]; then
    name="$older"
    val="${!older}"
  fi
  val="${val:-$default}"
  case "$val" in
    *[!0-9]*)
      die "$name must be a non-negative integer, got: '${val//[[:cntrl:]]/?}'"
      ;;
  esac
  # Drop leading zeros as text, then compare lengths before numbers: a value
  # of 2^63 or more would wrap in arithmetic and could pass as a small one.
  val="${val#"${val%%[!0]*}"}"
  val="${val:-0}"
  if [ "${#val}" -gt "${#max}" ] || [ "$val" -gt "$max" ]; then
    die "$name must be at most $max, got: '$val'"
  fi
  KNOB_VALUE="$val"
}

# Resolve the security-invariants library if present.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
INVARIANTS_LIB="$SCRIPT_DIR/lib/dev-story-security-invariants.sh"

# Working directory: resolve from PROJECT_PATH before any git operation. This
# comes after SCRIPT_DIR and INVARIANTS_LIB are derived from $0 above, so a
# relative invocation path still resolves the library correctly.
WORK_DIR="${PROJECT_PATH:-.}"
cd "$WORK_DIR" || die "cannot cd to $WORK_DIR"

# Non-git CWD guard: skip-with-warning when CWD is outside any git
# work tree, so dev-story steps degrade gracefully instead of HALT.
# shellcheck source=lib/non-git-cwd-guard.sh
. "$SCRIPT_DIR/lib/non-git-cwd-guard.sh"
non_git_cwd_skip "$SCRIPT_NAME" || exit 0

# Retry configuration. Read after the skip above (nothing is pushed there, so
# the values cannot matter) and before any push. The limits keep every delay
# at or below 30 * 2^4 = 480 seconds, far from integer overflow.
_read_knob 5 30 GAIA_GIT_PUSH_BACKOFF
BACKOFF="$KNOB_VALUE"
_read_knob 3 5 GAIA_GIT_PUSH_MAX_RETRIES GIT_PUSH_MAX_RETRIES
MAX_RETRIES="$KNOB_VALUE"
_read_knob 2 30 GAIA_GIT_PUSH_BACKOFF_BASE GIT_PUSH_BACKOFF_BASE
BACKOFF_BASE="$KNOB_VALUE"

# ---------- 1. Protected-branch refusal ----------
_branch_check_inline() {
  local branch
  branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "")"
  if [ -z "$branch" ]; then
    log "cannot determine current branch"
    return 1
  fi
  case "$branch" in
    main|staging)
      log "refuse to push from protected branch '$branch' — feature branches only"
      return 1
      ;;
  esac
  return 0
}

if [ -f "$INVARIANTS_LIB" ]; then
  # shellcheck disable=SC1090
  if ! ( source "$INVARIANTS_LIB" && assert_branch_not_protected ) 2>&1; then
    # The library writes its own descriptive message. Re-emit the current
    # branch in our own log line so users grep'ing for `git-push.sh` find it.
    branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")"
    log "refuse to push from protected branch '$branch'"
    exit 1
  fi
else
  _branch_check_inline || exit 1
fi

# ---------- 2. Push with classified retry ----------
BRANCH="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
[ -n "$BRANCH" ] || die "cannot determine current branch"

# Failure-classification patterns (checked in priority order).
AUTH_PATTERN='Authentication failed|Permission denied|Permission to .* denied'
PERM_REJECT_PATTERN='hook declined|protected branch|refname conflict|exists; cannot create|blocking reference'
# A rejection reason is the last thing on its line; \r and padding may follow.
REF_UPDATE_PATTERN='\[remote rejected\].*\((failed to update refs?|cannot lock ref .*)\)[[:space:]]*$'
TRANSIENT_REJECT_PATTERN='\[remote rejected\].*\((failed|failed to update refs?|cannot lock ref .*|reference already exists|reference does not exist|incorrect old value provided)\)[[:space:]]*$'
# Remote lines that carry the cause of a failed ref update, and the causes
# that clear by themselves: the lock file is held, or the ref moved, appeared
# or disappeared during the push.
REF_LOCK_LINE_PATTERN='cannot lock ref'
REMOTE_ERROR_LINE_PATTERN='^remote: *(error|fatal):'
TRANSIENT_DETAIL_PATTERN="cannot lock ref '[^']*': (Unable to create '.*[.]lock': File exists|is at [0-9a-f]+ but expected [0-9a-f]+|reference already exists|unable to resolve reference '[^']*'[[:space:])]*$)"
# git's own status line for a refused ref, whatever the reason.
ANY_REJECT_PATTERN='^[[:space:]]*! \[(remote )?rejected\]'
NET_PATTERN='Could not resolve host|Operation timed out|Connection timed out|Connection refused|Network is unreachable|TLS handshake|Couldn'\''t connect|temporarily unavailable'

OTHER_REJECT_LOG="push failed (other rejection) — no retry"

# Shared temp file for stderr capture across all push attempts.
ATTEMPT_OUTPUT_FILE="$(mktemp)"
trap 'rm -f "$ATTEMPT_OUTPUT_FILE"' EXIT

# Run one push attempt, capturing stderr for classification.
# Writes to ATTEMPT_OUTPUT_FILE and echoes stderr back to the terminal.
# Returns the git push exit code.
_attempt_push() {
  local rc
  set +e
  git push -u "$REMOTE" "$BRANCH" 2>"$ATTEMPT_OUTPUT_FILE"
  rc=$?
  set -e
  cat "$ATTEMPT_OUTPUT_FILE" >&2
  return "$rc"
}

# Test whether the last push attempt's stderr matches a pattern.
_err_matches() {
  grep -Eq "$1" "$ATTEMPT_OUTPUT_FILE"
}

# Test whether the last push attempt was rejected for a reason that can clear
# by itself. Call only after the auth and permanent patterns were ruled out.
_is_transient_reject() {
  local detail="$REF_LOCK_LINE_PATTERN"
  _err_matches "$TRANSIENT_REJECT_PATTERN" || return 1
  if _err_matches "$REF_UPDATE_PATTERN"; then
    detail="$REF_LOCK_LINE_PATTERN|$REMOTE_ERROR_LINE_PATTERN"
  fi
  # Any detail line without a known temporary cause makes it permanent.
  # (No `grep -q` here: an early exit would break the pipe under pipefail.)
  if grep -E "$detail" "$ATTEMPT_OUTPUT_FILE" \
      | grep -Ev "$TRANSIENT_DETAIL_PATTERN" >/dev/null; then
    return 1
  fi
  return 0
}

# --- First attempt ---
if _attempt_push; then
  log "pushed $BRANCH -> $REMOTE"
  exit 0
fi

# --- Classify the failure and retry where appropriate ---

# 1. Auth / permission — immediate fail, no retry.
if _err_matches "$AUTH_PATTERN"; then
  log "push failed (auth / permission) — no retry"
  exit 1
fi

# 2. Permanent rejection — immediate fail, no retry.
if _err_matches "$PERM_REJECT_PATTERN"; then
  log "push failed (permanent rejection) — no retry"
  exit 1
fi

# 3. Transient remote rejection — retry with bounded exponential backoff.
if _is_transient_reject; then
  attempt=0
  cause="transient remote rejection"
  while [ "$attempt" -lt "$MAX_RETRIES" ]; do
    attempt=$((attempt + 1))
    delay=$((BACKOFF_BASE * (1 << (attempt - 1))))
    log "$cause — retry $attempt/$MAX_RETRIES after ${delay}s"
    sleep "$delay"

    if _attempt_push; then
      log "pushed $BRANCH -> $REMOTE (after retry)"
      exit 0
    fi

    # Re-classify — a permanent error on any attempt fails immediately.
    if _err_matches "$AUTH_PATTERN"; then
      log "push failed (auth / permission) — no retry"
      exit 1
    fi
    if _err_matches "$PERM_REJECT_PATTERN"; then
      log "push failed (permanent rejection) — no retry"
      exit 1
    fi
    if _is_transient_reject; then
      cause="transient remote rejection"
    elif _err_matches "$ANY_REJECT_PATTERN"; then
      log "$OTHER_REJECT_LOG"
      exit 1
    elif _err_matches "$NET_PATTERN"; then
      cause="network error"
    else
      log "push failed (unclassified error) — no retry"
      exit 1
    fi
  done

  log "push failed after $MAX_RETRIES retries ($cause) — last error: $(cat "$ATTEMPT_OUTPUT_FILE" || true)"
  exit 1
fi

# 4. Any other rejection — immediate fail. The remote answered, so text that
# looks like a network error is part of its reason.
if _err_matches "$ANY_REJECT_PATTERN"; then
  log "$OTHER_REJECT_LOG"
  exit 1
fi

# 5. Network error — retry ONCE.
if _err_matches "$NET_PATTERN"; then
  log "transient network error detected — retrying once after ${BACKOFF}s backoff"
  sleep "$BACKOFF"

  if _attempt_push; then
    log "pushed $BRANCH -> $REMOTE (after retry)"
    exit 0
  fi

  log "second push attempt also failed — giving up"
  exit 1
fi

# 6. Catch-all — unclassified error. No retry.
log "push failed (unclassified error) — no retry"
exit 1
