#!/usr/bin/env bats
# test-automate-check-worktree.bats — Test Automation before merge.
#
# A project that reviews before push can run a story's listed tests in a
# separate clean copy of the story worktree's last commit. `review-order.sh
# commit-checkout --from-worktree` makes the copy, runs the check in it and
# removes it again. The tests use the real check and the real review gate on a
# made-up project in a temporary directory.
#
# The scripts are called by path, so a missing script fails these tests. No
# test here is skipped.

load 'test_helper.bash'

setup_file() {
  _litter_snapshot_before
  printf '%s\n' "$BASH_VERSION" >&3
}

setup() {
  common_setup
  unset REVIEW_GATE_PROOF_OF_EXECUTION GAIA_SHARED_CONFIG PROJECT_CONFIG GAIA_STATE_DIR CHECKPOINT_ROOT
  unset GAIA_CONFIG_DIR _GAIA_PATHS_LOADED IMPLEMENTATION_ARTIFACTS GAIA_PARALLEL_EXECUTION
  PLUGIN_DIR="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  REPO_DIR="$(cd "$PLUGIN_DIR/../.." && pwd)"
  RO="$PLUGIN_DIR/skills/gaia-dev-story/scripts/review-order.sh"
  CHECK="$PLUGIN_DIR/skills/gaia-test-automate/scripts/subcmd-check-merged.sh"
  GATE="$PLUGIN_DIR/scripts/review-gate.sh"
  mkdir -p "$TEST_TMP/home" "$TEST_TMP/tmp" "$TEST_TMP/ran"
  TEST_TMP="$(cd "$TEST_TMP" && pwd -P)"
  export HOME="$TEST_TMP/home" TMPDIR="$TEST_TMP/tmp" GIT_CONFIG_NOSYSTEM=1
  KEY="E$((900))-S$((3))"
  RAN="$TEST_TMP/ran"
  ROOT="$TEST_TMP/proj"
  WTS="$ROOT/.gaia-worktrees"
  WT="$WTS/$KEY"
  OUT="$ROOT/.gaia/state/review/test-automate/$KEY"
  mkdir -p "$ROOT/.gaia/config" "$ROOT/.gaia/state" "$ROOT/code" "$WTS"
  export PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT" PROJECT_PATH="$ROOT/code"
  CONFIG="$ROOT/.gaia/config/project-config.yaml"
  export PROJECT_CONFIG="$CONFIG"
  _config true

  git init -q -b staging "$ROOT/code"
  git -C "$ROOT/code" config user.email t@example.invalid
  git -C "$ROOT/code" config user.name t
  git -C "$ROOT/code" config commit.gpgsign false
  printf '*.local\n' > "$ROOT/code/.gitignore"
  git -C "$ROOT/code" add -A
  git -C "$ROOT/code" commit -qm base
  git -C "$ROOT/code" worktree add -q "$WT" -b "feat/$KEY-demo" 2>/dev/null
  mkdir -p "$WT/src" "$WT/tests"
  printf 'echo hello\n' > "$WT/src/alpha.sh"
  _listed_test "touch '$RAN/listed'" '[ "$(bash "$BATS_TEST_DIRNAME/../src/alpha.sh")" = hello ]'
  _commit story
  _story
}

teardown() {
  [ -z "${RUN_PID:-}" ] || kill -KILL "$RUN_PID" 2>/dev/null || true
  common_teardown
}

_config() { # _config <review_before_merge>
  cat > "$CONFIG" <<YAML
project_root: $ROOT
project_path: code
dev_story:
  review_before_merge: $1
ci_cd:
  promotion_chain:
    - id: staging
      name: Staging
      branch: staging
test_execution:
  tier_1:
    placement: local
    command: "bats tests/"
    timeout_seconds: 60
YAML
}

# _listed_test <body line>... — the story's one listed test file. The @test line
# is written by printf so that the outer run does not count it.
_listed_test() {
  { printf '#!/usr/bin/env bats\n'
    printf '%s\n' '@test "alpha" {' "$@" '}'; } > "$WT/tests/alpha.bats"
}

_commit() {
  git -C "$WT" add -A
  git -C "$WT" commit -qm "$1"
  HEAD_X="$(git -C "$WT" rev-parse HEAD)"
}

_story() {
  local g
  STORY="$ROOT/.gaia/artifacts/implementation-artifacts/epic-fixture/$KEY-demo/story.md"
  mkdir -p "${STORY%/*}"
  {
    printf '%s\n' '---' "template: 'story'" "key: \"$KEY\"" 'status: review' '---' '' '# Story: demo' '' \
      '### File List' '' '- `src/alpha.sh`' '- `tests/alpha.bats`' '' '## Review Gate' '' \
      '| Review | Status | Report | Reviewed SHA |' '|---|---|---|---|'
    for g in 'Code Review' 'QA Tests' 'Security Review' 'Test Automation' 'Test Review' 'Performance Review'; do
      printf '| %s | UNVERIFIED | — | absent |\n' "$g"
    done
  } > "$STORY"
}

_copy() { # _copy <command...> — run a command in a copy of the worktree's commit
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X" --from-worktree "$WT" -- "$@"
}

_check_args() {
  printf '%s\n' "$CHECK" "$KEY" --commit "$HEAD_X" --story-file "$STORY" --config "$CONFIG" \
    --from-worktree "$WT" --code-tree
}

_check() { # the command the skill text names
  local args=() a
  while IFS= read -r a; do args+=("$a"); done < <(_check_args)
  _copy "${args[@]}"
}

_evidence() { printf '%s/%s-%s-check-merged-evidence.json' "$OUT" "$KEY" "${1:-$HEAD_X}"; }
_report() { printf '%s/%s-%s-check-merged-report.md' "$OUT" "$KEY" "${1:-$HEAD_X}"; }

_exit_is() {
  [ "$status" -eq "$1" ] || { printf 'exit %s, expected %s: %s\n' "$status" "$1" "$output" >&2; return 1; }
}

_says() {
  [[ "$output" == *"$1"* ]] || { printf 'not said: %s\nin: %s\n' "$1" "$output" >&2; return 1; }
}

# The worktree directory and git's own list both hold only what was there before.
_no_copy_left() {
  local now list
  now="$(ls -A "$WTS")"
  list="$(git -C "$ROOT/code" worktree list --porcelain | grep -c '^worktree ')"
  [ "$now" = "${1:-$KEY}" ] || { printf 'left in the worktree directory:\n%s\n' "$now" >&2; return 1; }
  [ "$list" -eq "${2:-2}" ] || { git -C "$ROOT/code" worktree list >&2; return 1; }
}

_refused() { # nothing ran, nothing was written, no copy is left
  _exit_is 1
  [ ! -e "$RAN/listed" ]
  [ ! -e "$OUT" ]
  _no_copy_left "$@"
}

_gate() { # _gate <gate> <commit of the row> [commit of the evidence]
  run bash "$GATE" update --story "$KEY" --gate "$1" --verdict PASSED --sha "$2" --repo "$WT" \
    --report "$(_report "${3:-$2}")" --execution-evidence "$(_evidence "${3:-$2}")"
}

# ---------- the check in a clean copy ----------

@test "worktree check: runs the listed test in a copy and its evidence backs both test rows at that commit" {
  git -C "$ROOT/code" worktree list --porcelain > "$TEST_TMP/list.before"
  _check
  _exit_is 0
  [ -e "$RAN/listed" ]
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ]
  _no_copy_left
  git -C "$ROOT/code" worktree list --porcelain > "$TEST_TMP/list.after"
  cmp "$TEST_TMP/list.before" "$TEST_TMP/list.after"
  [ -z "$(git -C "$WT" status --porcelain --ignored)" ]
  _gate "Test Automation" "$HEAD_X"
  _exit_is 0
  _gate "Test Review" "$HEAD_X"
  _exit_is 0
  [ "$(grep -cE "^\| Test (Automation|Review) \| PASSED \|.*\| $HEAD_X \|" "$STORY")" -eq 2 ]
}

@test "worktree check: the report names the commit and the story worktree, and does not call the story merged" {
  _check
  _exit_is 0
  grep -qF "$HEAD_X" "$(_report)"
  grep -qF "$WT" "$(_report)"
  grep -qi 'temporary copy' "$(_report)"
  run grep -qi 'merged story' "$(_report)"
  [ "$status" -eq 1 ]
}

@test "worktree check: a listed test that needs an ignored local file fails in the copy" {
  _listed_test '[ -f "$BATS_TEST_DIRNAME/../settings.local" ]'
  _commit "needs a local file"
  printf 'x\n' > "$WT/settings.local"
  _check
  _exit_is 2
  _says "TESTS FAILED"
  [ -f "$WT/settings.local" ]
  _no_copy_left
}

@test "worktree check: an edit made and undone in the live worktree during the run does not matter" {
  # The listed test itself breaks the live file, tests its own copy, and undoes the edit.
  _listed_test "cp '$WT/src/alpha.sh' '$RAN/saved'" "printf 'echo broken\\n' > '$WT/src/alpha.sh'" \
    'got="$(bash "$BATS_TEST_DIRNAME/../src/alpha.sh")"' "cat '$WT/src/alpha.sh' > '$RAN/live'" \
    "cp '$RAN/saved' '$WT/src/alpha.sh'" '[ "$got" = hello ]'
  _commit "edits the live worktree"
  _check
  _exit_is 0
  grep -q broken "$RAN/live"
  [ -z "$(git -C "$WT" status --porcelain)" ]
  _no_copy_left
}

@test "worktree check: evidence of an earlier worktree commit is refused, naming both commits" {
  _check
  _exit_is 0
  local old="$HEAD_X"
  printf '# more\n' >> "$WT/src/alpha.sh"
  _commit next
  _gate "Test Automation" "$HEAD_X" "$old"
  _exit_is 1
  _says "$old"
  _says "$HEAD_X"
  grep -qF '| Test Automation | UNVERIFIED |' "$STORY"
}

# ---------- when it refuses ----------

@test "worktree check: refused in the default review order" {
  _config false
  _check
  _refused
  _says "dev_story.review_before_merge"
}

@test "worktree check: refused when the review order cannot be read" {
  _config sometimes
  _check
  _refused
}

@test "worktree check: a changed or untracked file in the story worktree stops the run and is named" {
  printf '# edit\n' >> "$WT/src/alpha.sh"
  _check
  _refused
  _says "$WT"
  _says "src/alpha.sh"
  _says "not committed"
  git -C "$WT" checkout -q -- src/alpha.sh
  printf 'x\n' > "$WT/new-file.txt"
  _check
  _refused
  _says "new-file.txt"
}

@test "worktree check: refused for a commit that is not the worktree's last commit" {
  local base
  base="$(git -C "$ROOT/code" rev-parse HEAD)"
  HEAD_X="$base"
  _check
  _refused
  _says "$base"
  _says "$(git -C "$WT" rev-parse HEAD)"
}

@test "worktree check: refused for another story's branch, a detached worktree and the main checkout" {
  git -C "$WT" checkout -q -b "feat/${KEY}9-other"
  _check
  _refused
  git -C "$WT" checkout -q --detach
  _check
  _refused
  git -C "$ROOT/code" checkout -q -b "feat/$KEY-main"
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$(git -C "$ROOT/code" rev-parse HEAD)" \
    --from-worktree "$ROOT/code" -- touch "$RAN/listed"
  _refused
  _says "linked worktree"
}

@test "worktree check: refused without a command, with --remove, or for a missing directory" {
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X" --from-worktree "$WT"
  _exit_is 2
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X" --from-worktree "$WT" --
  _exit_is 2
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X" --remove --from-worktree "$WT" -- true
  _exit_is 2
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X" -- true
  _exit_is 2
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X" --from-worktree "$WT-none" -- true
  _refused
}

@test "commit-checkout: every other call still refuses the unmerged commit, also in the review-before-push order" {
  run bash "$RO" commit-checkout --story-key "$KEY" --commit "$HEAD_X"
  _refused
  _says "not on the integration branch"
  # A copy made by hand is not accepted as a review checkout either.
  git -C "$ROOT/code" worktree add -q --detach "$WTS/$KEY-commit-${HEAD_X:0:12}" "$HEAD_X" 2>/dev/null
  run bash "$RO" check-worktree --story-key "$KEY" --path "$WTS/$KEY-commit-${HEAD_X:0:12}"
  _exit_is 1
}

# ---------- removing the copy ----------

@test "worktree copy: exists while the command runs, is a detached checkout of the commit, and is then gone" {
  # shellcheck disable=SC2016 # expanded by the inner shell
  _copy bash -c 'printf "%s\n" "$2" > "$1/path"; git -C "$2" rev-parse HEAD > "$1/head"
    git -C "$2" symbolic-ref -q HEAD > "$1/branch"; exit 7' _ "$RAN"
  _exit_is 7
  [ "$(cat "$RAN/head")" = "$HEAD_X" ]
  [ ! -s "$RAN/branch" ]
  [ "$(cat "$RAN/path")" != "$WT" ]
  [ ! -e "$(cat "$RAN/path")" ]
  _no_copy_left
}

@test "worktree copy: removed after a run that left files in it, and that run gives no evidence" {
  _listed_test 'printf x > "$BATS_TEST_DIRNAME/../left-behind.txt"' 'printf x > "$BATS_TEST_DIRNAME/../left.local"'
  _commit "leaves files"
  _check
  _exit_is 3
  _no_copy_left
  [ ! -e "$WT/left-behind.txt" ]
}

@test "worktree copy: only its own path is removed" {
  local near="$KEY-copy-${HEAD_X:0:12}" merged
  mkdir "$WTS/$near" "$WTS/$near-1"
  printf 'keep\n' > "$WTS/$near-1/keep"
  merged="$(git -C "$ROOT/code" rev-parse HEAD)"
  git -C "$ROOT/code" worktree add -q --detach "$WTS/$KEY-commit-${merged:0:12}" "$merged" 2>/dev/null
  # A worktree record whose directory is gone belongs to somebody else too.
  git -C "$ROOT/code" worktree add -q --detach "$WTS/gone" "$merged" 2>/dev/null
  mv "$WTS/gone" "$TEST_TMP/gone"
  ls -A "$WTS" > "$TEST_TMP/dirs.before"
  git -C "$ROOT/code" worktree list --porcelain > "$TEST_TMP/list.before"
  _check
  _exit_is 0
  _copy false
  _exit_is 1
  ls -A "$WTS" > "$TEST_TMP/dirs.after"
  git -C "$ROOT/code" worktree list --porcelain > "$TEST_TMP/list.after"
  cmp "$TEST_TMP/dirs.before" "$TEST_TMP/dirs.after"
  cmp "$TEST_TMP/list.before" "$TEST_TMP/list.after"
  [ "$(cat "$WTS/$near-1/keep")" = keep ]
}

@test "worktree copy: removed when making it fails half way, and the command does not run" {
  printf '#!/bin/sh\nexit 1\n' > "$ROOT/code/.git/hooks/post-checkout"
  chmod +x "$ROOT/code/.git/hooks/post-checkout"
  _check
  _refused
}

# _interrupt <signal> <exit code> — signal the running check while its listed
# test runs; the test's own process must end too.
_interrupt() {
  local n=0 rc=0 args=() a child
  _listed_test "echo \$\$ > '$RAN/child'" "ls -A '$WTS' > '$RAN/during'" 'sleep 60'
  _commit "slow $1"
  rm -f "$RAN/child"
  while IFS= read -r a; do args+=("$a"); done < <(_check_args)
  # A background job of a script ignores INT; perl puts the default back.
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or die' bash "$RO" commit-checkout --story-key "$KEY" \
    --commit "$HEAD_X" --from-worktree "$WT" -- "${args[@]}" > "$TEST_TMP/log" 2>&1 3>&- &
  RUN_PID=$!
  while [ ! -s "$RAN/child" ]; do
    n=$((n + 1))
    { [ "$n" -lt 300 ] && kill -0 "$RUN_PID" 2>/dev/null; } || { cat "$TEST_TMP/log" >&2; return 1; }
    sleep 0.1
  done
  child="$(cat "$RAN/child")"
  [ "$(grep -c . "$RAN/during")" -eq 2 ]
  kill -"$1" "$RUN_PID"
  wait "$RUN_PID" || rc=$?
  RUN_PID=""
  [ "$rc" -eq "$2" ] || { printf 'exit %s, expected %s\n' "$rc" "$2" >&2; cat "$TEST_TMP/log" >&2; return 1; }
  _no_copy_left
  if kill -0 "$child" 2>/dev/null; then echo "the listed test is still running" >&2; return 1; fi
  [ ! -e "$(_evidence)" ]
}

@test "worktree copy: removed after an interrupt (TERM)" { _interrupt TERM 143; }
@test "worktree copy: removed after an interrupt (INT)" { _interrupt INT 130; }
@test "worktree copy: removed after an interrupt (HUP)" { _interrupt HUP 129; }

@test "worktree copy: a test that sends itself INT behaves as in a direct run" {
  local rc=0
  # shellcheck disable=SC2016 # expanded by the inner shell
  perl -e '$SIG{INT} = "DEFAULT"; exec @ARGV or die' bash "$RO" commit-checkout --story-key "$KEY" \
    --commit "$HEAD_X" --from-worktree "$WT" -- bash -c 'kill -INT $$; exit 5' || rc=$?
  [ "$rc" -eq 130 ]
  _no_copy_left
}

# ---------- the skill text and the command pages ----------

_require() {
  local f
  for f in "$@"; do
    [ -f "$f" ] || { echo "missing file under test: $f" >&2; return 1; }
  done
}

@test "text: slot 4 checks a story worktree only in the review-before-push order and keeps the read-only review otherwise" {
  local rar="$PLUGIN_DIR/skills/gaia-run-all-reviews/SKILL.md" line
  _require "$rar"
  line="$(grep -F '**story worktree, `review-order.sh mode` prints `pre-push`**' "$rar")"
  [[ "$line" == *"--check-worktree"* ]]
  line="$(grep -F '**story worktree, `review-order.sh mode` prints `default`**' "$rar")"
  [[ "$line" == *"read-only review (Review Phases 1–7)"* ]]
  [[ "$line" == *"cannot record PASSED"* ]]
}

@test "text: the Test Automation skill names the command, the clean-copy rule and the uncommitted-change limit" {
  local ta="$PLUGIN_DIR/skills/gaia-test-automate/SKILL.md"
  _require "$ta"
  grep -qF -- '| `--check-worktree`' "$ta"
  grep -qF -- '--story-key {story_key} --commit "$_sha" --from-worktree "$_wt" -- ' "$ta"
  grep -qF 'an uncommitted change made after the check started is not detected' "$ta"
}

@test "docs: both command pages describe the check before merge and when it applies" {
  local f
  for f in "$REPO_DIR/documentation/commands/gaia-review-all.html" "$REPO_DIR/documentation/commands/gaia-test-automate.html"; do
    _require "$f"
    grep -q -- '--check-worktree' "$f"
    grep -q 'dev_story.review_before_merge' "$f"
  done
}
