#!/usr/bin/env bats
# dev-story-push-verification.bats — coverage for plugins/gaia/scripts/verify-push.sh
#
# Story: E55-S10 — Add post-step push-verification to dev-story finalize
#
# Coverage matrix (mirrors AC4):
#   - (a) verification SUCCEEDS — local HEAD sha matches `git ls-remote --heads origin <branch>` -> exit 0
#   - (b) verification FAILS — sha mismatch (push silently dropped / ref-update rejected) -> exit non-zero
#   - (c) verification FAILS — branch missing on origin (regression case for sprint-37
#         silent-push incident E53-S244 / E69-S4) -> exit non-zero with diagnostic
#   - (d) protected-branch skip — main / staging skip silently
#   - (e) env-override skip — GAIA_PUSH_VERIFY=skip exits 0 silently
#   - (f) finalize integration — when verifier exits non-zero, finalize.sh halts BEFORE
#         writing checkpoint or emitting lifecycle event (and proceeds on success)
#   - (g) non-git CWD skip-with-warning + detached HEAD skip (audit-v2-migration /
#         cluster-7-chain regression seen during E55-S10 dev)
#   - (h) missing push remote — with a promotion chain configured, finalize
#         refuses (exit 1, names the remote, no checkpoint, no event); the
#         message never carries git error text, a URL or credentials; with no
#         chain, or on a skip path, finalize still completes.
#
# Tests are consolidated to keep CI runtime under the bats-tests 5-minute wall.

load 'test_helper.bash'

setup() {
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH
  common_setup
  VERIFY_PUSH="$BATS_TEST_DIRNAME/../scripts/verify-push.sh"
  FINALIZE="$BATS_TEST_DIRNAME/../skills/gaia-dev-story/scripts/finalize.sh"
  # A missing script must fail every test, never skip it.
  [ -x "$VERIFY_PUSH" ]
  [ -x "$FINALIZE" ]
  cd "$TEST_TMP"
  STUB_BIN="$TEST_TMP/stub-bin"
  mkdir -p "$STUB_BIN"
  REAL_GIT="$(command -v git)"
  export REAL_GIT
  "$REAL_GIT" init -q -b feat/E55-S10-test
  "$REAL_GIT" config user.email "dev@example.com"
  "$REAL_GIT" config user.name "Dev"
  "$REAL_GIT" commit -q --allow-empty -m "init"
  # Push verification refuses when the remote is not configured, so the
  # success / mismatch paths need an origin remote; the ls-remote call itself
  # is answered by the git shim. Missing-remote tests remove it.
  "$REAL_GIT" remote add origin "$TEST_TMP/no-such-remote.git"
  # Keep every state write and config read inside the fixture.
  export PROJECT_CONFIG="$TEST_TMP/.gaia/config/project-config.yaml"
  export CHECKPOINT_PATH="$TEST_TMP/mem/checkpoints" MEMORY_PATH="$TEST_TMP/mem"
  mkdir -p "$CHECKPOINT_PATH"
  unset GAIA_VERIFY_PUSH_REMOTE GAIA_PUSH_VERIFY
  export PATH="$STUB_BIN:$PATH"
  _install_git_shim
}

teardown() { common_teardown; }

# Install a `git` shim that delegates to REAL_GIT EXCEPT for `ls-remote`.
# Behavior is controlled per-call via env vars:
#   GAIA_LSREMOTE_SHA   — sha to emit (default: real HEAD)
#   GAIA_LSREMOTE_EMPTY — if "1", emit no output (branch absent on remote)
_install_git_shim() {
  cat > "$STUB_BIN/git" <<'SHIM'
#!/usr/bin/env bash
if [ "$1" = "ls-remote" ]; then
  if [ "${GAIA_LSREMOTE_EMPTY:-0}" = "1" ]; then exit 0; fi
  branch="${4:-}"
  sha="${GAIA_LSREMOTE_SHA:-$($REAL_GIT rev-parse HEAD)}"
  printf '%s\trefs/heads/%s\n' "$sha" "$branch"
  exit 0
fi
exec "$REAL_GIT" "$@"
SHIM
  chmod +x "$STUB_BIN/git"
}

# Fail when the output contains the given fixed string. A bare `! grep` does
# not fail a bats test, so the negation is spelled out.
_absent() {
  if grep -F -- "$1" <<<"$output" >/dev/null; then
    printf 'unexpected text in output: %s\n' "$1" >&2
    return 1
  fi
}

# Write a fixture config with a promotion chain.
_configure_chain() {
  mkdir -p .gaia/config
  cat > .gaia/config/project-config.yaml <<'YAML'
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAML
}

# Assert finalize wrote neither a checkpoint nor a lifecycle event.
_assert_no_finalize_writes() {
  [ ! -e "$CHECKPOINT_PATH/gaia-dev-story.yaml" ]
  [ ! -e "$MEMORY_PATH/lifecycle-events.jsonl" ]
}

# Assert the output carries no raw git error text, URL or credentials.
_assert_no_leak() {
  _absent "fatal:"
  _absent "ls-remote failed"
  _absent "://"
  _absent "no-such-remote.git"
  _absent "s3cret"
}

# happy path: ls-remote sha matches local HEAD -> exit 0.
@test "verify-push: success when remote sha matches local HEAD" {
  run "$VERIFY_PUSH"
  [ "$status" -eq 0 ]
}

# failure paths: sha mismatch AND branch absent on origin both halt.
# Combines two distinct failure modes into one @test to amortize git-init.
@test "verify-push: HALTs on sha mismatch AND on branch-absent (silent push regression)" {
  GAIA_LSREMOTE_SHA="0000000000000000000000000000000000000000" run "$VERIFY_PUSH"
  [ "$status" -ne 0 ]
  grep -Ei "sha mismatch|differs|expected" <<<"$output" >/dev/null

  GAIA_LSREMOTE_EMPTY=1 run "$VERIFY_PUSH"
  [ "$status" -ne 0 ]
  grep -Ei "not found|absent|missing" <<<"$output" >/dev/null
}

# Skip paths: protected-branch (main / staging) AND env-override AND
# detached HEAD AND non-git CWD must all exit 0 silently. Combined to
# avoid 4x git-init cost.
@test "verify-push: skip exit 0 on protected branch / env override / detached HEAD / non-git CWD" {
  # main
  "$REAL_GIT" checkout -q -b main
  run "$VERIFY_PUSH"
  [ "$status" -eq 0 ]

  # staging
  "$REAL_GIT" checkout -q -b staging
  run "$VERIFY_PUSH"
  [ "$status" -eq 0 ]

  # GAIA_PUSH_VERIFY=skip with otherwise-failing remote state
  "$REAL_GIT" checkout -q feat/E55-S10-test
  GAIA_LSREMOTE_EMPTY=1 GAIA_PUSH_VERIFY=skip run "$VERIFY_PUSH"
  [ "$status" -eq 0 ]

  # detached HEAD (CI PR check-out + audit-v2-migration regression)
  "$REAL_GIT" checkout -q --detach HEAD
  run "$VERIFY_PUSH"
  [ "$status" -eq 0 ]
  grep -Ei "detached HEAD|no branch to verify" <<<"$output" >/dev/null

  # non-git CWD
  rm -rf .git
  run "$VERIFY_PUSH"
  [ "$status" -eq 0 ]
  grep -Ei "skipped \(non-git CWD\)" <<<"$output" >/dev/null
}

@test "verify-push: refuses a missing remote, naming it without git error text" {
  "$REAL_GIT" remote remove origin
  "$REAL_GIT" remote add upstream "$TEST_TMP/no-such-remote.git"
  rm -f "$STUB_BIN/git"
  run "$VERIFY_PUSH"
  [ "$status" -eq 1 ]
  grep -F "remote 'origin' is not configured" <<<"$output" >/dev/null
  _assert_no_leak

  GAIA_VERIFY_PUSH_REMOTE=fork run "$VERIFY_PUSH"
  [ "$status" -eq 1 ]
  grep -F "remote 'fork' is not configured" <<<"$output" >/dev/null
  _assert_no_leak
}

@test "verify-push: a remote value that is not a plain name is refused and never printed" {
  rm -f "$STUB_BIN/git"
  for v in "https://bob:s3cret@example.invalid/r.git" "bob-s3cret@example.invalid:r.git" "s3cret/r"; do
    GAIA_VERIFY_PUSH_REMOTE="$v" run "$VERIFY_PUSH"
    [ "$status" -eq 1 ]
    grep -F "GAIA_VERIFY_PUSH_REMOTE is not a remote name" <<<"$output" >/dev/null
    _absent "$v"
    _absent "example.invalid"
    _assert_no_leak
  done
}

# finalize halts BEFORE checkpoint when verify fails, and emits the
# verify-pass log line when verify succeeds. The origin remote comes from
# setup(); the ls-remote call itself is answered by the git shim.
@test "finalize.sh: halts on verify failure AND proceeds past verify on success" {
  _configure_chain
  GAIA_LSREMOTE_EMPTY=1 run "$FINALIZE"
  [ "$status" -ne 0 ]
  grep -Ei "verify-push|push verification" <<<"$output" >/dev/null
  _assert_no_finalize_writes

  run "$FINALIZE"
  [ "$status" -eq 0 ]
  grep -F "push verification passed" <<<"$output" >/dev/null
}

# Regression: a project with no promotion chain (and so no push step) must
# finalize, with or without a remote. The real ls-remote is used here.
@test "finalize.sh: skips push verification when no promotion chain is configured" {
  rm -f "$STUB_BIN/git"
  run "$FINALIZE"
  [ "$status" -eq 0 ]
  grep -F "push verification skipped" <<<"$output" >/dev/null
  grep -F "no promotion chain configured" <<<"$output" >/dev/null
  grep -F "finalize complete" <<<"$output" >/dev/null
  _absent "push verification failed"
  _absent "ls-remote"

  "$REAL_GIT" remote remove origin
  rm -f "$CHECKPOINT_PATH/gaia-dev-story.yaml" "$MEMORY_PATH/lifecycle-events.jsonl"
  run "$FINALIZE"
  [ "$status" -eq 0 ]
  grep -F "no promotion chain configured" <<<"$output" >/dev/null
  grep -F "finalize complete" <<<"$output" >/dev/null
  [ -e "$CHECKPOINT_PATH/gaia-dev-story.yaml" ]
}

# With a promotion chain and no remote, the branch was never pushed: finalize
# must refuse instead of closing the story.
@test "finalize.sh: refuses when a promotion chain is configured and the repository has no remote" {
  _configure_chain
  "$REAL_GIT" remote remove origin
  rm -f "$STUB_BIN/git"
  run "$FINALIZE"
  [ "$status" -eq 1 ]
  grep -F "remote 'origin' is not configured" <<<"$output" >/dev/null
  grep -F "refusing to finalize" <<<"$output" >/dev/null
  _absent "push verification skipped"
  _absent "finalize complete"
  _assert_no_finalize_writes
  _assert_no_leak
}

@test "finalize.sh: refuses when only another remote exists, naming origin" {
  _configure_chain
  "$REAL_GIT" remote remove origin
  "$REAL_GIT" remote add upstream "$TEST_TMP/no-such-remote.git"
  rm -f "$STUB_BIN/git"
  run "$FINALIZE"
  [ "$status" -eq 1 ]
  grep -F "remote 'origin' is not configured" <<<"$output" >/dev/null
  _assert_no_finalize_writes
  _assert_no_leak
}

@test "finalize.sh: refuses when the custom push remote is missing, naming it" {
  _configure_chain
  rm -f "$STUB_BIN/git"
  GAIA_VERIFY_PUSH_REMOTE=fork run "$FINALIZE"
  [ "$status" -eq 1 ]
  grep -F "remote 'fork' is not configured" <<<"$output" >/dev/null
  _assert_no_finalize_writes
  _assert_no_leak

  GAIA_VERIFY_PUSH_REMOTE="https://bob:s3cret@example.invalid/r.git" run "$FINALIZE"
  [ "$status" -eq 1 ]
  grep -F "GAIA_VERIFY_PUSH_REMOTE is not a remote name" <<<"$output" >/dev/null
  _absent "example.invalid"
  _assert_no_finalize_writes
  _assert_no_leak
}

# The skip paths stay with verify-push.sh: detached HEAD, a protected branch
# and GAIA_PUSH_VERIFY=skip finalize even with a chain and no remote.
@test "finalize.sh: chain and no remote still finalize on detached HEAD / staging / skip override" {
  _configure_chain
  "$REAL_GIT" remote remove origin
  rm -f "$STUB_BIN/git"

  GAIA_PUSH_VERIFY=skip run "$FINALIZE"
  [ "$status" -eq 0 ]
  grep -F "finalize complete" <<<"$output" >/dev/null

  "$REAL_GIT" checkout -q -b staging
  run "$FINALIZE"
  [ "$status" -eq 0 ]
  grep -F "finalize complete" <<<"$output" >/dev/null

  "$REAL_GIT" checkout -q --detach HEAD
  run "$FINALIZE"
  [ "$status" -eq 0 ]
  grep -F "finalize complete" <<<"$output" >/dev/null
}
