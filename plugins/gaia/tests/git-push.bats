#!/usr/bin/env bats
# git-push.bats — coverage for plugins/gaia/scripts/git-push.sh
#
# Originally scaffolded for auto-reviews helper scripts — bats coverage
#
# Coverage matrix:
#   First attempt
#   - success: one push, exit 0
#   - network error, a connection timeout included: retried once after the
#     backoff, then success or failure
#   - rejection with an unknown reason: fails at once, also when the output
#     contains network-like text
#   - fails at once, with the classification logged: authentication,
#     permission (two wordings), hook declined, protected branch, permanent
#     and transient rejections mixed, unclassified error
#   - local branch is main or staging: refused before any push
#   Transient remote rejection
#   - retried with exponential backoff, then success
#   - default retry count and delays; on exhaustion the last line carries the
#     retry count and the last error
#   - met on a retry: authentication, hook declined, unknown rejections and
#     unclassified errors stop at once; network errors use up the remaining
#     retries
#   - the reason must end its line; a ref name is not taken for the reason
#   Retry variables
#   - both name sets, precedence, empty values, zero, and the maximums
#   - non-integer and too large values refused before any push, on one line
#   - the network backoff has the same checks, and no older name
#   - leading zeros read as decimal, for the count and for the delays
#   - not checked outside a git work tree
#   - documented in the script header and in the reference
#   Test isolation
#   - setup clears retry and shim variables inherited from the environment
#
# All tests stub `git push` via a fake `git` shim on PATH that records call
# count and returns a stage-controlled exit code per call.

load 'test_helper.bash'

setup() {
  common_setup
  GIT_PUSH="$(cd "$BATS_TEST_DIRNAME/../scripts" && pwd)/git-push.sh"
  cd "$TEST_TMP"
  STUB_BIN="$TEST_TMP/stub-bin"
  mkdir -p "$STUB_BIN"
  # The shim relies on real git for `rev-parse`. Resolve real git path now.
  REAL_GIT="$(command -v git)"
  export REAL_GIT
  # Initialize a real git repo for branch operations.
  "$REAL_GIT" init -q -b feat/dummy
  "$REAL_GIT" config user.email "dev@example.com"
  "$REAL_GIT" config user.name "Dev"
  "$REAL_GIT" commit -q --allow-empty -m "init"
  export PATH="$STUB_BIN:$PATH"
  # Speed up retries — drop sleep to a no-op in the script under test.
  export GAIA_GIT_PUSH_BACKOFF=0
  unset GAIA_GIT_PUSH_MAX_RETRIES GAIA_GIT_PUSH_BACKOFF_BASE
  unset GIT_PUSH_MAX_RETRIES GIT_PUSH_BACKOFF_BASE
  # Every shim variable, including the numbered per-call messages.
  unset "${!GAIA_PUSH_FAIL_@}"
}

teardown() { common_teardown; }

# Write a git shim that delegates everything to REAL_GIT EXCEPT `push`.
# For `push`, behavior is controlled by env vars set per test:
#   GAIA_PUSH_FAIL_FIRST_N — number of initial calls to fail
#   GAIA_PUSH_FAIL_MSG     — stderr message when failing
#   GAIA_PUSH_FAIL_FOREVER — if set to 1, every call fails
_install_git_shim() {
  cat > "$STUB_BIN/git" <<'SHIM'
#!/usr/bin/env bash
COUNTER_FILE="${TEST_TMP}/push-count"
if [ "$1" = "push" ]; then
  count=0
  [ -f "$COUNTER_FILE" ] && count="$(cat "$COUNTER_FILE")"
  count=$((count + 1))
  printf '%d\n' "$count" > "$COUNTER_FILE"
  # Per-call message override: GAIA_PUSH_FAIL_MSG_<N> takes priority
  # over the shared GAIA_PUSH_FAIL_MSG.  Backward-compatible — when no
  # per-call vars are set, falls back to the shared value.
  _msg_var="GAIA_PUSH_FAIL_MSG_${count}"
  _per_call="${!_msg_var:-}"
  _msg="${_per_call:-${GAIA_PUSH_FAIL_MSG:-fatal: push failed}}"
  if [ "${GAIA_PUSH_FAIL_FOREVER:-0}" = "1" ]; then
    printf '%s\n' "$_msg" >&2
    exit 1
  fi
  if [ -n "${GAIA_PUSH_FAIL_FIRST_N:-}" ] && [ "$count" -le "$GAIA_PUSH_FAIL_FIRST_N" ]; then
    printf '%s\n' "$_msg" >&2
    exit 1
  fi
  printf 'pushed\n'
  exit 0
fi
exec "$REAL_GIT" "$@"
SHIM
  chmod +x "$STUB_BIN/git"
}

# _assert_last_line <text> — the script's final log line is exactly <text>.
_assert_last_line() {
  if [ "${output##*$'\n'}" != "gaia/git-push.sh: $1" ]; then
    printf 'expected last line: %s\noutput:\n%s\n' "$1" "$output" >&2
    return 1
  fi
}

# ---------------------------------------------------------------------------
# Test isolation
# ---------------------------------------------------------------------------

@test "git-push: setup clears inherited retry and shim variables" {
  local name
  local names="GAIA_GIT_PUSH_MAX_RETRIES GAIA_GIT_PUSH_BACKOFF_BASE
    GIT_PUSH_MAX_RETRIES GIT_PUSH_BACKOFF_BASE GAIA_PUSH_FAIL_FIRST_N
    GAIA_PUSH_FAIL_FOREVER GAIA_PUSH_FAIL_MSG GAIA_PUSH_FAIL_MSG_1
    GAIA_PUSH_FAIL_MSG_12"
  for name in $names; do export "$name=1"; done
  setup
  for name in $names; do
    if [ -n "${!name+set}" ]; then
      printf 'still set after setup: %s\n' "$name" >&2
      return 1
    fi
  done
}

# ---------------------------------------------------------------------------
# Happy path
# ---------------------------------------------------------------------------

@test "git-push: happy path on feature branch, single push call, exit 0" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
}

# ---------------------------------------------------------------------------
# Retry on transient network error
# ---------------------------------------------------------------------------

@test "git-push: retries ONCE on Could not resolve host, then succeeds" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FIRST_N=1 GAIA_PUSH_FAIL_MSG="fatal: Could not resolve host: github.com"
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "2" ]
}

# ---------------------------------------------------------------------------
# Fail-fast on auth errors — no retry
# ---------------------------------------------------------------------------

@test "git-push: fail-fast on Permission denied (publickey), no retry" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="ERROR: Permission denied (publickey)."
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  # Single attempt — auth errors must not retry.
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
  _assert_last_line "push failed (auth / permission) — no retry"
}

# ---------------------------------------------------------------------------
# Protected-branch refusal — main / staging
# ---------------------------------------------------------------------------

@test "git-push: refuses to push from main" {
  "$REAL_GIT" checkout -q -b main
  _install_git_shim
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [[ "$output" == *"main"* ]] || return 1
  # No push attempt should have been made.
  [ ! -f "$TEST_TMP/push-count" ] || [ "$(cat "$TEST_TMP/push-count")" = "0" ]
}

@test "git-push: refuses to push from staging" {
  "$REAL_GIT" checkout -q -b staging
  _install_git_shim
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [[ "$output" == *"staging"* ]]
}

# ---------------------------------------------------------------------------
# After two transient failures still fails — only ONE retry.
# ---------------------------------------------------------------------------

@test "git-push: two consecutive network errors -> fails (only one retry)" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FIRST_N=2 GAIA_PUSH_FAIL_MSG="fatal: Could not resolve host"
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "2" ]
}

# ===========================================================================
# Sleep stub for backoff-sequence verification (used by new tests only;
# existing network-retry tests use GAIA_GIT_PUSH_BACKOFF=0 and real sleep).
# ===========================================================================
_install_sleep_stub() {
  cat > "$STUB_BIN/sleep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "${TEST_TMP}/sleep.log"
STUB
  chmod +x "$STUB_BIN/sleep"
}

# ===========================================================================
# Transient remote-rejection retry — new behaviour (RED tests)
# ===========================================================================

@test "git-push: transient remote rejection retries with backoff then succeeds" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FIRST_N=1
  export GAIA_PUSH_FAIL_MSG="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (failed)"
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "2" ]
}

@test "git-push: transient rejection backoff sequence is 2s 4s 8s" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FIRST_N=3
  export GAIA_PUSH_FAIL_MSG="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (failed)"
  export GIT_PUSH_MAX_RETRIES=3
  export GIT_PUSH_BACKOFF_BASE=2
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(_push_count)" = "4" ]
  [ "$(_sleep_list)" = "2 4 8 " ]
}

@test "git-push: default retries run out, last line has the count and last error" {
  _setup_rejected_push
  # The fourth push is the last one by default; give it its own error text.
  export GAIA_PUSH_FAIL_MSG_4="$REJECTED (failed to update ref)"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "4" ]
  [ "$(_sleep_list)" = "2 4 8 " ]
  _assert_last_line "push failed after 3 retries (transient remote rejection) — last error: $GAIA_PUSH_FAIL_MSG_4"
}

@test "git-push: invalid GIT_PUSH_MAX_RETRIES dies with validation error" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GIT_PUSH_MAX_RETRIES=abc
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [[ "$output" == *"GIT_PUSH_MAX_RETRIES"* ]]
}

@test "git-push: invalid GIT_PUSH_BACKOFF_BASE dies with validation error" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GIT_PUSH_BACKOFF_BASE=foo
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [[ "$output" == *"GIT_PUSH_BACKOFF_BASE"* ]]
}

# ===========================================================================
# Mixed permanent + transient rejection — GREEN-from-start guard.
# Current code already fast-fails all rejections. This guard ensures the new
# classifier does not accidentally retry when permanent rejection text is
# also present in stderr.
# ===========================================================================

@test "git-push: mixed permanent and transient rejection does not retry" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG=$'! [remote rejected] refs/heads/a -> refs/heads/a (failed)\n! [remote rejected] refs/heads/b -> refs/heads/b (hook declined)'
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
  _assert_last_line "push failed (permanent rejection) — no retry"
}

# ===========================================================================
# Green-from-start guards — preserved fast-fail behaviour for permanent
# errors.  These pass against the current code (no new behaviour required)
# and lock down the existing classification so the new retry logic cannot
# regress them.
# ===========================================================================

@test "git-push: Authentication failed exits immediately without retry" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="fatal: Authentication failed for 'https://github.com/user/repo.git'"
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
  _assert_last_line "push failed (auth / permission) — no retry"
}

@test "git-push: remote Permission to denied exits immediately without retry" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="remote: Permission to user/repo.git denied to bot"
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
  _assert_last_line "push failed (auth / permission) — no retry"
}

@test "git-push: hook declined rejection exits immediately without retry" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (hook declined)"
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
  _assert_last_line "push failed (permanent rejection) — no retry"
}

@test "git-push: protected branch rejection exits immediately without retry" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="! [remote rejected] refs/heads/main -> refs/heads/main (protected branch)"
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  [ "$(cat "$TEST_TMP/push-count")" = "1" ]
  _assert_last_line "push failed (permanent rejection) — no retry"
}

@test "git-push: unclassified error on the first push is not retried" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="fatal: something unexpected"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "1" ]
  [ "$(_sleep_list)" = "" ]
  _assert_last_line "push failed (unclassified error) — no retry"
}

# ===========================================================================
# Retry re-classification — permanent error surfacing on a later attempt
# must stop retries immediately (same message/exit as a first-attempt
# permanent failure).
# ===========================================================================

@test "git-push: auth error on transient-rejection retry stops immediately" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FOREVER=1
  # Call 1 (initial attempt): bare transient rejection.
  export GAIA_PUSH_FAIL_MSG_1="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (failed)"
  # Call 2 (first retry): auth error — must stop immediately.
  export GAIA_PUSH_FAIL_MSG_2="fatal: Authentication failed for 'https://github.com/user/repo.git'"
  export GIT_PUSH_MAX_RETRIES=3
  export GIT_PUSH_BACKOFF_BASE=2
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  # Exactly 2 push calls: initial + 1 retry that hit auth.
  [ "$(cat "$TEST_TMP/push-count")" = "2" ]
  # Only 1 sleep entry — backoff before the retry that returned auth.
  [ -f "$TEST_TMP/sleep.log" ]
  [ "$(wc -l < "$TEST_TMP/sleep.log")" -eq 1 ]
  _assert_last_line "push failed (auth / permission) — no retry"
}

@test "git-push: hook declined on transient-rejection retry stops immediately" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FOREVER=1
  # Call 1 (initial attempt): bare transient rejection.
  export GAIA_PUSH_FAIL_MSG_1="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (failed)"
  # Call 2 (first retry): permanent rejection — must stop immediately.
  export GAIA_PUSH_FAIL_MSG_2="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (hook declined)"
  export GIT_PUSH_MAX_RETRIES=3
  export GIT_PUSH_BACKOFF_BASE=2
  run "$GIT_PUSH"
  [ "$status" -ne 0 ]
  # Exactly 2 push calls: initial + 1 retry that hit hook declined.
  [ "$(cat "$TEST_TMP/push-count")" = "2" ]
  # Only 1 sleep entry.
  [ -f "$TEST_TMP/sleep.log" ]
  [ "$(wc -l < "$TEST_TMP/sleep.log")" -eq 1 ]
  _assert_last_line "push failed (permanent rejection) — no retry"
}

# ===========================================================================
# Leading-zero normalization — values like 08 or 09 must be treated as
# decimal (not octal) in arithmetic; the script normalizes to base 10
# after validation.
# ===========================================================================

@test "git-push: leading-zero backoff base 08 is treated as decimal 8" {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FIRST_N=2
  export GAIA_PUSH_FAIL_MSG="! [remote rejected] refs/heads/feat/some-thing -> refs/heads/feat/some-thing (failed)"
  export GIT_PUSH_BACKOFF_BASE=08
  export GIT_PUSH_MAX_RETRIES=2
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(_push_count)" = "3" ]
  # Backoff: 8*2^0=8, 8*2^1=16
  [ "$(_sleep_list)" = "8 16 " ]
}

@test "git-push: leading-zero retry count 02 is logged and applied as decimal 2" {
  _setup_rejected_push
  export GIT_PUSH_MAX_RETRIES=02
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "3" ]
  [ "$(_sleep_list)" = "2 4 " ]
  [[ "$output" == *"retry 1/2 after 2s"* ]] || return 1
  [[ "$output" == *"retry 2/2 after 4s"* ]] || return 1
  _assert_last_line "push failed after 2 retries (transient remote rejection) — last error: $GAIA_PUSH_FAIL_MSG"
}

# ===========================================================================
# Retry variables — names, limits, and when they are checked
# ===========================================================================

REJECTED="! [remote rejected] feat/some-thing -> feat/some-thing"

# On a feature branch, with every push rejected as transient unless the test
# says otherwise.
_setup_rejected_push() {
  "$REAL_GIT" checkout -q -b feat/some-thing
  _install_git_shim
  _install_sleep_stub
  export GAIA_PUSH_FAIL_FOREVER=1
  export GAIA_PUSH_FAIL_MSG="$REJECTED (failed)"
}

_push_count() { cat "$TEST_TMP/push-count" 2>/dev/null || echo 0; }
_sleep_list() {
  [ -f "$TEST_TMP/sleep.log" ] || return 0
  tr '\n' ' ' < "$TEST_TMP/sleep.log"
}
_reset_counts() { rm -f "$TEST_TMP/push-count" "$TEST_TMP/sleep.log"; }

# _assert_refused <name> <value> <text the message must contain>
_assert_refused() {
  _reset_counts
  run env "$1=$2" "$GIT_PUSH"
  if [ "$status" -ne 1 ] || [ "$(_push_count)" != "0" ] \
      || [[ "$output" != *"$1 must be $3"* ]]; then
    printf '%s=%s: status %s, %s pushes, output:\n%s\n' \
      "$1" "$2" "$status" "$(_push_count)" "$output" >&2
    return 1
  fi
}

@test "git-push: GAIA_ retry variables set the count and the delays" {
  _setup_rejected_push
  export GAIA_GIT_PUSH_MAX_RETRIES=2 GAIA_GIT_PUSH_BACKOFF_BASE=7
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "3" ]
  [ "$(_sleep_list)" = "7 14 " ]
}

@test "git-push: older retry variable names still set the count and the delays" {
  _setup_rejected_push
  export GIT_PUSH_MAX_RETRIES=2 GIT_PUSH_BACKOFF_BASE=7
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "3" ]
  [ "$(_sleep_list)" = "7 14 " ]
}

@test "git-push: GAIA_ retry variables win over the older names" {
  _setup_rejected_push
  export GAIA_GIT_PUSH_MAX_RETRIES=1 GAIA_GIT_PUSH_BACKOFF_BASE=7
  export GIT_PUSH_MAX_RETRIES=3 GIT_PUSH_BACKOFF_BASE=1
  run "$GIT_PUSH"
  [ "$(_push_count)" = "2" ]
  [ "$(_sleep_list)" = "7 " ]
  # An empty value counts as not set.
  _reset_counts
  export GAIA_GIT_PUSH_MAX_RETRIES="" GAIA_GIT_PUSH_BACKOFF_BASE=""
  run "$GIT_PUSH"
  [ "$(_push_count)" = "4" ]
  [ "$(_sleep_list)" = "1 2 4 " ]
}

@test "git-push: retry variables above the maximum are refused before any push" {
  _setup_rejected_push
  local prefix value
  # 2^63, 2^64 and 2^64+2 wrap to a negative number, 0 and 2 in arithmetic.
  for prefix in GAIA_ ""; do
    for value in 6 10 64 9223372036854775808 18446744073709551616 18446744073709551618; do
      _assert_refused "${prefix}GIT_PUSH_MAX_RETRIES" "$value" "at most 5"
    done
    for value in 31 100 9223372036854775808 18446744073709551616 18446744073709551618; do
      _assert_refused "${prefix}GIT_PUSH_BACKOFF_BASE" "$value" "at most 30"
    done
  done
}

@test "git-push: invalid network backoff is refused before any push" {
  _setup_rejected_push
  local value
  for value in abc -1 1.5 5s 0x2 " 2"; do
    _assert_refused GAIA_GIT_PUSH_BACKOFF "$value" "a non-negative integer"
  done
  for value in 31 100 9223372036854775808 18446744073709551616 18446744073709551618; do
    _assert_refused GAIA_GIT_PUSH_BACKOFF "$value" "at most 30"
  done
}

@test "git-push: valid network backoff is the delay before the network retry" {
  _setup_rejected_push
  export GAIA_PUSH_FAIL_MSG="fatal: Could not resolve host: example.invalid"
  local pair
  # <value>:<delay>; an empty value counts as not set.
  for pair in 30:30 0030:30 08:8 0:0 :5; do
    _reset_counts
    export GAIA_GIT_PUSH_BACKOFF="${pair%%:*}"
    run "$GIT_PUSH"
    [ "$status" -eq 1 ]
    [ "$(_push_count)" = "2" ]
    [ "$(_sleep_list)" = "${pair##*:} " ]
  done
  _reset_counts
  unset GAIA_GIT_PUSH_BACKOFF
  run "$GIT_PUSH"
  [ "$(_sleep_list)" = "5 " ]
}

@test "git-push: a line break in a refused value does not add an output line" {
  _setup_rejected_push
  local name value
  for name in GAIA_GIT_PUSH_BACKOFF GAIA_GIT_PUSH_MAX_RETRIES \
      GAIA_GIT_PUSH_BACKOFF_BASE GIT_PUSH_MAX_RETRIES GIT_PUSH_BACKOFF_BASE; do
    for value in $'1\npushed feat/x -> origin' $'2\n' $'3\r\nforged' $'4\rforged'; do
      _assert_refused "$name" "$value" "a non-negative integer"
      case "$output" in
        *$'\n'*|*$'\r'*)
          printf '%s: more than one line:\n%s\n' "$name" "$output" >&2
          return 1
          ;;
      esac
    done
  done
}

@test "git-push: non-integer retry variables are refused before any push" {
  _setup_rejected_push
  local name value
  for name in GAIA_GIT_PUSH_MAX_RETRIES GAIA_GIT_PUSH_BACKOFF_BASE \
      GIT_PUSH_MAX_RETRIES GIT_PUSH_BACKOFF_BASE; do
    for value in abc -1 1.5 0x2 " 2"; do
      _assert_refused "$name" "$value" "a non-negative integer"
    done
  done
}

@test "git-push: retry variables at the maximum give positive, bounded delays" {
  _setup_rejected_push
  export GAIA_GIT_PUSH_MAX_RETRIES=0005 GAIA_GIT_PUSH_BACKOFF_BASE=00000000000000000000030
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "6" ]
  [ "$(_sleep_list)" = "30 60 120 240 480 " ]
}

@test "git-push: zero retries and zero backoff are accepted" {
  _setup_rejected_push
  GAIA_GIT_PUSH_MAX_RETRIES=0 run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "1" ]
  _reset_counts
  GAIA_GIT_PUSH_BACKOFF_BASE=00 run "$GIT_PUSH"
  [ "$(_push_count)" = "4" ]
  [ "$(_sleep_list)" = "0 0 0 " ]
}

@test "git-push: outside a git work tree an invalid retry variable still skips" {
  mkdir -p "$TEST_TMP/no-repo"
  # Stop the upward search, since TEST_TMP itself is a repository.
  export GIT_CEILING_DIRECTORIES="$TEST_TMP"
  cd "$TEST_TMP/no-repo"
  local name
  for name in GAIA_GIT_PUSH_MAX_RETRIES GIT_PUSH_MAX_RETRIES \
      GAIA_GIT_PUSH_BACKOFF_BASE GIT_PUSH_BACKOFF_BASE GAIA_GIT_PUSH_BACKOFF; do
    run env "$name=abc" "$GIT_PUSH"
    [ "$status" -eq 0 ]
    [[ "$output" == *"skipped (non-git CWD)"* ]] || return 1
  done
}

@test "git-push: retry variables are documented in the header and the reference" {
  local reference="$BATS_TEST_DIRNAME/../knowledge/env-var-reference.md"
  local header name row
  header="$(sed -n '/^set -euo/q;p' "$GIT_PUSH")"
  for name in GAIA_GIT_PUSH_MAX_RETRIES:3:5 GAIA_GIT_PUSH_BACKOFF_BASE:2:30 \
      GIT_PUSH_MAX_RETRIES:3:5 GIT_PUSH_BACKOFF_BASE:2:30 \
      GAIA_GIT_PUSH_BACKOFF:5:30; do
    row="$(grep -F "| \`${name%%:*}\` |" "$reference")"
    [[ "$row" == *"maximum"*"\`${name##*:}\`"* ]] || return 1
    name="${name%:*}"
    [[ "$row" == *"| \`${name#*:}\` |" ]] || return 1
    [[ "$header" == *" ${name%%:*}"* ]] || return 1
  done
  [[ "$header" == *"Default 3, maximum 5."* ]] || return 1
  [[ "$header" == *"Default 2, maximum 30."* ]] || return 1
  [[ "$header" == *"Default 5, maximum 30."* ]] || return 1
}

# ===========================================================================
# Retry classification — network and unclassified errors met on a retry
# ===========================================================================

@test "git-push: network error on a rejection retry is named and retried" {
  _setup_rejected_push
  unset GAIA_PUSH_FAIL_FOREVER
  export GAIA_PUSH_FAIL_FIRST_N=2
  export GAIA_PUSH_FAIL_MSG_2="fatal: Could not resolve host: example.invalid"
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(_push_count)" = "3" ]
  [ "$(_sleep_list)" = "2 4 " ]
  [[ "$output" == *"network error — retry 2/3 after 4s"* ]] || return 1
  [[ "$output" != *"unclassified"* ]] || return 1
}

@test "git-push: network errors on rejection retries stay within the retry limit" {
  _setup_rejected_push
  export GAIA_PUSH_FAIL_MSG_1="$REJECTED (failed)"
  export GAIA_PUSH_FAIL_MSG="fatal: Could not resolve host: example.invalid"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "4" ]
  [ "$(_sleep_list)" = "2 4 8 " ]
  [[ "$output" == *"push failed after 3 retries (network error)"* ]] || return 1
}

@test "git-push: unclassified error on a rejection retry stops immediately" {
  _setup_rejected_push
  export GAIA_PUSH_FAIL_MSG_2="fatal: something unexpected"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "2" ]
  [ "$(_sleep_list)" = "2 " ]
  [[ "$output" == *"push failed (unclassified error) — no retry"* ]] || return 1
}

@test "git-push: connection timeout on the first push is retried once" {
  _setup_rejected_push
  export GAIA_GIT_PUSH_BACKOFF=7
  export GAIA_PUSH_FAIL_MSG="ssh: connect to host example.invalid port 22: Connection timed out"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "2" ]
  [ "$(_sleep_list)" = "7 " ]
  _assert_last_line "second push attempt also failed — giving up"
}

@test "git-push: connection timeouts on rejection retries stay within the limit" {
  _setup_rejected_push
  export GAIA_PUSH_FAIL_MSG_1="$REJECTED (failed)"
  export GAIA_PUSH_FAIL_MSG="ssh: connect to host example.invalid port 22: Connection timed out"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "4" ]
  [ "$(_sleep_list)" = "2 4 8 " ]
  [[ "$output" == *"push failed after 3 retries (network error)"* ]] || return 1
}

OTHER_REJECTION_LOG="push failed (other rejection) — no retry"

@test "git-push: unknown rejection with network-like text is not retried" {
  _setup_rejected_push
  local message
  for message in \
      "remote: error: storage temporarily unavailable
 $REJECTED (internal error)" \
      " $REJECTED (service temporarily unavailable)" \
      "remote: Connection timed out
 ! [rejected]        feat/some-thing -> feat/some-thing (fetch first)"; do
    _assert_pushes 1 "$message"
    [ "$(_sleep_list)" = "" ]
    _assert_last_line "$OTHER_REJECTION_LOG"
  done
}

@test "git-push: unknown rejection with network-like text stops the retries" {
  _setup_rejected_push
  export GAIA_PUSH_FAIL_MSG_2="remote: error: storage temporarily unavailable
 $REJECTED (internal error)"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_push_count)" = "2" ]
  [ "$(_sleep_list)" = "2 " ]
  _assert_last_line "$OTHER_REJECTION_LOG"
}

@test "git-push: a network error that only mentions a rejection is retried" {
  _setup_rejected_push
  _assert_pushes 2 "remote: the last push was [rejected]
fatal: Could not resolve host: example.invalid"
}

# ===========================================================================
# Rejection reason — must end the line, trailing whitespace aside
# ===========================================================================

# _assert_pushes <expected attempts> <message>
_assert_pushes() {
  _reset_counts
  GAIA_PUSH_FAIL_MSG="$2" run "$GIT_PUSH"
  if [ "$status" -ne 1 ] || [ "$(_push_count)" != "$1" ]; then
    printf 'expected %s attempts, got %s (status %s) for: %q\n' \
      "$1" "$(_push_count)" "$status" "$2" >&2
    return 1
  fi
}

@test "git-push: transient reason is retried plain, CR-terminated and padded" {
  _setup_rejected_push
  local reason
  for reason in "(failed)" "(failed to update ref)" \
      "(cannot lock ref 'refs/heads/x': reference already exists)"; do
    _assert_pushes 4 "$REJECTED $reason"
    _assert_pushes 4 "$REJECTED $reason"$'\r'
    _assert_pushes 4 "$REJECTED $reason   "
  done
}

@test "git-push: text after the transient reason is not retried" {
  _setup_rejected_push
  _assert_pushes 1 "$REJECTED (failed) see the server log"
  _assert_pushes 1 "$REJECTED (failed to update ref) see the server log"
}

@test "git-push: a ref name containing (failed) is not taken for the reason" {
  _setup_rejected_push
  local ref
  for ref in "feat/a(failed)b" "feat/a(failed)"; do
    _assert_pushes 1 "! [remote rejected] $ref -> $ref (shallow update not allowed)"
    _assert_pushes 1 "! [remote rejected] $ref -> $ref (hook declined)"
    _assert_pushes 4 "! [remote rejected] $ref -> $ref (failed)"
  done
}
