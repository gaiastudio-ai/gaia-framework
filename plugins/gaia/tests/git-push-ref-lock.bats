#!/usr/bin/env bats
# git-push-ref-lock.bats — git-push.sh against a remote whose ref is locked,
# has moved, or cannot be created.
#
# Two kinds of test:
#   - real bare remote: the remote's own wording is what gets classified, so
#     these hold on whatever git version runs them;
#   - git shim: replays the wording of other git versions and hosts.
#
# `sleep` is a stub that records the delay and runs an optional action, so a
# lock can be released at an exact retry instead of after a wall-clock wait.

load 'test_helper.bash'

setup() {
  common_setup
  GIT_PUSH="$(cd "$BATS_TEST_DIRNAME/../scripts" && pwd)/git-push.sh"
  REAL_GIT="$(command -v git)"
  export REAL_GIT
  STUB_BIN="$TEST_TMP/stub-bin"
  REMOTE_REPO="$TEST_TMP/remote.git"
  WORK="$TEST_TMP/work"
  mkdir -p "$STUB_BIN"
  export REMOTE_REPO
  unset GIT_PUSH_MAX_RETRIES GIT_PUSH_BACKOFF_BASE ON_SLEEP
  unset GAIA_GIT_PUSH_MAX_RETRIES GAIA_GIT_PUSH_BACKOFF_BASE

  "$REAL_GIT" init -q --bare "$REMOTE_REPO"
  "$REAL_GIT" init -q -b main "$WORK"
  "$REAL_GIT" -C "$WORK" config user.email "dev@example.invalid"
  "$REAL_GIT" -C "$WORK" config user.name "Dev"
  "$REAL_GIT" -C "$WORK" commit -q --allow-empty -m "init"
  "$REAL_GIT" -C "$WORK" remote add origin "$REMOTE_REPO"
  cd "$WORK"

  cat > "$STUB_BIN/sleep" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$TEST_TMP/sleep.log"
if [ -n "${ON_SLEEP:-}" ]; then
  . "$ON_SLEEP"
fi
STUB
  # Counts pushes. Runs the real push unless PUSH_MSG replays a rejection.
  cat > "$STUB_BIN/git" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "push" ]; then
  printf 'push\n' >> "$TEST_TMP/push.log"
  if [ -n "${PUSH_MSG:-}" ]; then
    printf '%s\n' "$PUSH_MSG" >&2
    exit 1
  fi
fi
exec "$REAL_GIT" "$@"
STUB
  chmod +x "$STUB_BIN/sleep" "$STUB_BIN/git"
  export PATH="$STUB_BIN:$PATH"
}

teardown() {
  cd /
  common_teardown
}

_pushes() { awk 'END { print NR }' "$TEST_TMP/push.log"; }
_sleeps() {
  [ -f "$TEST_TMP/sleep.log" ] || return 0
  tr '\n' ' ' < "$TEST_TMP/sleep.log"
}
_remote_sha() { "$REAL_GIT" -C "$REMOTE_REPO" rev-parse --verify -q "refs/heads/$1"; }
_lock_ref() {
  mkdir -p "$(dirname "$REMOTE_REPO/refs/heads/$1")"
  : > "$REMOTE_REPO/refs/heads/$1.lock"
}

# Replays one rejection and asserts the number of push attempts.
_assert_attempts() {
  local expected="$1"
  export PUSH_MSG="$2" GIT_PUSH_MAX_RETRIES=2
  rm -f "$TEST_TMP/push.log" "$TEST_TMP/sleep.log"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  if [ "$(_pushes)" != "$expected" ]; then
    printf 'expected %s attempts, got %s for:\n%s\n' "$expected" "$(_pushes)" "$PUSH_MSG" >&2
    return 1
  fi
}

# ---------- real remote: lock ----------

@test "git-push ref lock: new branch, lock released mid-retry, push succeeds" {
  "$REAL_GIT" checkout -q -b feat/retry-test
  _lock_ref feat/retry-test
  # Release at the second backoff, so one retry still meets the lock.
  cat > "$TEST_TMP/release.sh" <<'ACT'
if [ "$(awk 'END { print NR }' "$TEST_TMP/sleep.log")" = "2" ]; then
  rm -f "$REMOTE_REPO/refs/heads/feat/retry-test.lock"
fi
ACT
  export ON_SLEEP="$TEST_TMP/release.sh"
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(_pushes)" = "3" ]
  [ "$(_sleeps)" = "2 4 " ]
  [ "$(_remote_sha feat/retry-test)" = "$("$REAL_GIT" rev-parse HEAD)" ]
}

@test "git-push ref lock: existing branch, lock released mid-retry, push succeeds" {
  "$REAL_GIT" checkout -q -b feat/retry-test
  "$REAL_GIT" push -q origin feat/retry-test
  "$REAL_GIT" commit -q --allow-empty -m "next"
  _lock_ref feat/retry-test
  printf 'rm -f "$REMOTE_REPO/refs/heads/feat/retry-test.lock"\n' > "$TEST_TMP/release.sh"
  export ON_SLEEP="$TEST_TMP/release.sh"
  run "$GIT_PUSH"
  [ "$status" -eq 0 ]
  [ "$(_pushes)" = "2" ]
  [ "$(_remote_sha feat/retry-test)" = "$("$REAL_GIT" rev-parse HEAD)" ]
}

@test "git-push ref lock: lock never released, fails with retry count and last error" {
  "$REAL_GIT" checkout -q -b feat/retry-test
  _lock_ref feat/retry-test
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_pushes)" = "4" ]
  [ "$(_sleeps)" = "2 4 8 " ]
  local tail_text="${output##*push failed after 3 retries}"
  [ "$tail_text" != "$output" ]
  [[ "$tail_text" == *"last error:"*"[remote rejected]"* ]]
}

@test "git-push ref lock: ref moved during the push is retried, then reported as stale" {
  "$REAL_GIT" checkout -q -b feat/retry-test
  "$REAL_GIT" push -q origin feat/retry-test
  "$REAL_GIT" commit -q --allow-empty -m "next"
  # The remote advances the ref after this push has read it.
  cat > "$REMOTE_REPO/hooks/update" <<'HOOK'
#!/bin/sh
unset GIT_QUARANTINE_PATH
export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a
other=$(echo other | git commit-tree "$3^{tree}")
git update-ref "$1" "$other"
HOOK
  chmod +x "$REMOTE_REPO/hooks/update"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  # The retry sees the new value, and a non-fast-forward is not retried.
  [ "$(_pushes)" = "2" ]
  [[ "$output" == *"[rejected]"* ]]
}

# ---------- real remote: permanent ----------

@test "git-push ref lock: branch name below an existing branch does not retry" {
  "$REAL_GIT" push -q origin main:refs/heads/feat/x
  "$REAL_GIT" checkout -q -b feat/x/y
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_pushes)" = "1" ]
  [ -z "$(_sleeps)" ]
  [[ "$output" == *"permanent rejection"* ]]
}

@test "git-push ref lock: branch name above an existing branch does not retry" {
  "$REAL_GIT" push -q origin main:refs/heads/feat/x/y
  "$REAL_GIT" checkout -q -b feat/x
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_pushes)" = "1" ]
  [[ "$output" == *"permanent rejection"* ]]
}

@test "git-push ref lock: hook decline that also prints failed to update ref does not retry" {
  "$REAL_GIT" checkout -q -b feat/retry-test
  printf '#!/bin/sh\necho "error: failed to update ref" >&2\nexit 1\n' > "$REMOTE_REPO/hooks/update"
  chmod +x "$REMOTE_REPO/hooks/update"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_pushes)" = "1" ]
  [[ "$output" == *"permanent rejection"* ]]
}

# ---------- replayed wording ----------

REJECT=' ! [remote rejected] feat/x -> feat/x'
# git pads the remote's lines with spaces.
PAD='        '

@test "git-push ref lock: temporary wordings are retried" {
  "$REAL_GIT" checkout -q -b feat/x
  local ref="cannot lock ref 'refs/heads/feat/x'"
  local sha=fa52dd5dc52ed47058695cd03cfb05a3d3ffe7a1
  _assert_attempts 3 "$REJECT (failed to update ref)"
  _assert_attempts 3 "$REJECT (failed to update refs)"
  _assert_attempts 3 "$REJECT (reference already exists)"
  _assert_attempts 3 "$REJECT (reference does not exist)"
  _assert_attempts 3 "$REJECT (incorrect old value provided)"
  _assert_attempts 3 "$REJECT ($ref: is at $sha but expected $sha)"
  _assert_attempts 3 "remote: error: $ref: Unable to create '/r.git/./refs/heads/feat/x.lock': File exists.$PAD
$REJECT (failed to update ref)"
  _assert_attempts 3 "remote: error: $ref: is at $sha but expected $sha$PAD
$REJECT (failed to update ref)"
  _assert_attempts 3 "remote: error: $ref: reference already exists$PAD
$REJECT (failed to update ref)"
  _assert_attempts 3 "remote: error: $ref: unable to resolve reference 'refs/heads/feat/x'$PAD
$REJECT (failed to update ref)"
}

@test "git-push ref lock: permanent and unknown wordings are not retried" {
  "$REAL_GIT" checkout -q -b feat/x
  local ref="cannot lock ref 'refs/heads/feat/x'"
  _assert_attempts 1 "$REJECT (refname conflict)"
  _assert_attempts 1 "remote: error: $ref: 'refs/heads/feat' exists; cannot create 'refs/heads/feat/x'$PAD
$REJECT (failed to update ref)"
  _assert_attempts 1 "$REJECT ($ref: 'refs/heads/feat' exists; cannot create 'refs/heads/feat/x')"
  _assert_attempts 1 "remote: error: $ref: there is a non-empty directory './refs/heads/feat/x' blocking reference 'refs/heads/feat/x'$PAD
$REJECT (failed to update ref)"
  _assert_attempts 1 "remote: error: $ref: unable to resolve reference 'refs/heads/feat/x': reference broken$PAD
$REJECT (failed to update ref)"
  _assert_attempts 1 "remote: error: $ref: Unable to create '/r.git/./refs/heads/feat/x.lock': Permission denied$PAD
$REJECT (failed to update ref)"
  _assert_attempts 1 "remote: error: $ref: Unable to create '/r.git/./refs/heads/feat/x.lock': No space left on device$PAD
$REJECT (failed to update ref)"
  _assert_attempts 1 "remote: error: GH006: Protected branch update failed for refs/heads/feat/x.$PAD
$REJECT (failed to update ref)"
  _assert_attempts 1 "$REJECT (failed to update ref)
 ! [remote rejected] b -> b (protected branch hook declined)"
}

@test "git-push ref lock: name conflict met on a retry stops the retries" {
  "$REAL_GIT" checkout -q -b feat/x/y
  _lock_ref feat/x/y
  # While this push waits, the lock goes away and feat/x is created.
  cat > "$TEST_TMP/conflict.sh" <<'ACT'
rm -rf "$REMOTE_REPO/refs/heads/feat/x"
"$REAL_GIT" push -q origin main:refs/heads/feat/x
ACT
  export ON_SLEEP="$TEST_TMP/conflict.sh"
  run "$GIT_PUSH"
  [ "$status" -eq 1 ]
  [ "$(_pushes)" = "2" ]
  [[ "$output" == *"permanent rejection"* ]]
}
