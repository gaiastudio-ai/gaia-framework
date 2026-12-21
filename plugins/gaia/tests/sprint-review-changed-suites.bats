#!/usr/bin/env bats
# sprint-review-changed-suites.bats — tests for
# .github/scripts/sprint-review-changed-suites.sh, the sprint-review execution
# check that runs the bats suites of the scripts a sprint changed.
#
# Each test builds a small git repository with the real suite mapper in it and
# puts a stub `bats` first on PATH. The stub logs the files it is given and
# fails when one of them contains the word BROKEN.

load 'test_helper.bash'

setup() {
  common_setup
  SRC_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  RUNNER="$SRC_ROOT/.github/scripts/sprint-review-changed-suites.sh"

  # Where the fixture repository keeps its scripts. Kept in a variable because
  # the names below exist only there, not in this repository.
  SCRIPTS=plugins/gaia/scripts

  REPO="$TEST_TMP/repo"
  STATE="$TEST_TMP/state"
  BATS_LOG="$TEST_TMP/bats.log"
  export BATS_LOG
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
  export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  mkdir -p "$REPO/.github/scripts" "$REPO/plugins/gaia/scripts" \
    "$REPO/plugins/gaia/tests" "$STATE" "$TEST_TMP/bin" "$TEST_TMP/tmp"
  export TMPDIR="$TEST_TMP/tmp"

  cat > "$TEST_TMP/bin/bats" <<'STUB'
#!/usr/bin/env bash
rc=0
printf '%s ' "$@" > "$BATS_LOG.args"
for a in "$@"; do
  case "$a" in
    *.bats)
      printf '%s\n' "$a" >> "$BATS_LOG"
      if grep -q BROKEN "$a"; then echo "not ok 1 $a"; rc=1; else echo "ok 1 $a"; fi ;;
  esac
done
exit "$rc"
STUB
  chmod +x "$TEST_TMP/bin/bats"
  export PATH="$TEST_TMP/bin:$PATH"

  cp "$SRC_ROOT/.github/scripts/diff-select-tests.sh" "$REPO/.github/scripts/"
  git -C "$REPO" init -q
  for n in alpha beta gamma; do
    echo "echo $n" > "$REPO/plugins/gaia/scripts/$n.sh"
    echo "# $n suite" > "$REPO/plugins/gaia/tests/$n.bats"
  done
  echo "echo lonely" > "$REPO/plugins/gaia/scripts/lonely.sh"
  echo "docs" > "$REPO/README.md"
  _commit "chore: start"
  _sprint sprint-7 review E1-S1 E1-S2:in-progress
}

teardown() { cd / && common_teardown; }

_commit() { git -C "$REPO" add -A && git -C "$REPO" commit -q -m "$1"; }

_change() { # <path> <message>
  echo "# changed" >> "$REPO/$1"
  _commit "$2"
}

_sprint() { # <id> <status> <key>[:<status>]...   (story status: done)
  local id="$1" st="$2" k ks
  shift 2
  {
    printf 'sprint_id: "%s"\nstatus: %s\nstories:\n' "$id" "$st"
    for k in "$@"; do
      ks=done
      case "$k" in *:*) ks="${k#*:}"; k="${k%%:*}" ;; esac
      printf '  - key: "%s"\n    status: "%s"\n' "$k" "$ks"
    done
  } > "$STATE/sprint-status-$id.yaml"
}

_run() {
  cd "$REPO" || return 1
  run bash "$RUNNER" --head "$(git rev-parse HEAD)" --state-dir "$STATE" "$@"
}

_has() { grep -qF -- "$1" <<< "$output" || { echo "missing: $1"; echo "$output"; return 1; }; }

@test "runs only the suites of scripts changed by the sprint's stories" {
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  _change "$SCRIPTS/beta.sh" $'fix: b\n\nStory: E1-S2'
  _change "$SCRIPTS/gamma.sh" $'fix: other sprint\n\nRefs E1-S9'
  _run
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(sort "$BATS_LOG" | tr '\n' ' ')" = "plugins/gaia/tests/alpha.bats plugins/gaia/tests/beta.bats " ] || return 1
}

@test "prints the pinned commit, the story commits and each script's suites" {
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  local c; c="$(git -C "$REPO" rev-parse HEAD)"
  _run
  [ "$status" -eq 0 ] || return 1
  _has "sprint-7"
  _has "$c"
  _has "$SCRIPTS/alpha.sh -> plugins/gaia/tests/alpha.bats"
  _has "E1-S2: no commit"
}

@test "a failing suite makes the command fail" {
  echo "BROKEN" >> "$REPO/plugins/gaia/tests/alpha.bats"
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  _run
  [ "$status" -ne 0 ] || return 1
  _has "FAILED"
}

@test "tests tagged hardware-dependent are left out, as in CI" {
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  _run
  [ "$status" -eq 0 ] || return 1
  grep -qF -- "--filter-tags !hardware-dependent " "$BATS_LOG.args" || { cat "$BATS_LOG.args"; return 1; }
}

@test "a changed bats file is run itself" {
  _change plugins/gaia/tests/gamma.bats $'test: g\n\nRefs E1-S1'
  _run
  [ "$status" -eq 0 ] || return 1
  [ "$(cat "$BATS_LOG")" = "plugins/gaia/tests/gamma.bats" ] || return 1
}

@test "a sprint that changed no script runs no suite and passes" {
  _change README.md $'docs: r\n\nRefs E1-S1'
  _run
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "no script changed"
  [ ! -e "$BATS_LOG" ] || return 1
}

@test "a changed script without a suite is named and does not fail" {
  _change "$SCRIPTS/lonely.sh" $'fix: l\n\nRefs E1-S1'
  _run
  [ "$status" -eq 0 ] || return 1
  _has "$SCRIPTS/lonely.sh -> no suite mapped"
  [ ! -e "$BATS_LOG" ] || return 1
}

@test "a story key does not match a longer key or a mention in the text" {
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S11'
  _change "$SCRIPTS/beta.sh" $'fix: b, a follow-up to E1-S1\n\nRefs E1-S9'
  _run
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
  _has "E1-S1: no commit"
}

@test "a done story that no commit names is an error, not a pass" {
  echo "BROKEN" >> "$REPO/plugins/gaia/tests/alpha.bats"
  _change "$SCRIPTS/alpha.sh" 'fix: a (#12)'
  _run
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
  _has "no commit names these done stories: E1-S1"
  [ ! -e "$BATS_LOG" ] || return 1
}

@test "a done story without a commit is accepted only when it is named" {
  _sprint sprint-7 review E1-S1 E1-S3 E1-S4
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  _run --no-commit E1-S3
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
  _has "no commit names these done stories: E1-S4"
  _run --no-commit E1-S3 --no-commit E1-S4
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "E1-S3: no commit names this story (accepted by --no-commit)"
  _has "alpha.bats"
}

@test "the suites come from the pinned commit, not from the checkout" {
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  local c; c="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" checkout -q --detach HEAD~1
  echo "BROKEN" >> "$REPO/plugins/gaia/tests/alpha.bats"
  cd "$REPO" || return 1
  run bash "$RUNNER" --head "$c" --state-dir "$STATE"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$BATS_LOG")" = "plugins/gaia/tests/alpha.bats" ] || return 1
}

@test "a shallow repository can test a fetched head that is on no branch" {
  # Two commits, so that a clone of depth 1 really is shallow.
  _change README.md 'docs: r'
  local shallow="$TEST_TMP/shallow" c before
  git clone -q --depth 1 "file://$REPO" "$shallow"
  [ "$(git -C "$shallow" rev-parse --is-shallow-repository)" = "true" ] || return 1
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  c="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$shallow" fetch -q --refmap= --no-write-fetch-head origin HEAD
  [ -z "$(git -C "$shallow" for-each-ref --contains "$c")" ] || return 1
  before="$(git -C "$shallow" for-each-ref; cat "$shallow/.git/shallow")"
  cd "$shallow" || return 1
  run bash "$RUNNER" --head "$c" --state-dir "$STATE"
  [ "$status" -eq 0 ] || { echo "$status $output"; return 1; }
  [ "$(cat "$BATS_LOG")" = "plugins/gaia/tests/alpha.bats" ] || return 1
  [ "$before" = "$(git -C "$shallow" for-each-ref; cat "$shallow/.git/shallow")" ] || return 1
}

@test "an unknown head commit is an error" {
  cd "$REPO" || return 1
  run bash "$RUNNER" --head 1111111111111111111111111111111111111111 --state-dir "$STATE"
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
}

@test "no sprint in review is an error" {
  _sprint sprint-7 active E1-S1
  _run
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
  _has "no sprint is in review"
}

@test "two sprints in review are an error unless one is named" {
  _sprint sprint-8 review E1-S3
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  _run
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
  _run --sprint sprint-7
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "alpha.bats"
}

@test "the status proxy of the same sprint is not counted twice" {
  _change README.md $'docs: r\n\nRefs E1-S1'
  cp "$STATE/sprint-status-sprint-7.yaml" "$STATE/sprint-status.yaml"
  _run
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "a mapper failure is an error, not an empty selection" {
  printf '#!/usr/bin/env bash\nexit 3\n' > "$REPO/.github/scripts/diff-select-tests.sh"
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  _run
  [ "$status" -eq 2 ] || { echo "$status $output"; return 1; }
}

@test "leaves the repository and the temp folder as they were" {
  _change "$SCRIPTS/alpha.sh" $'fix: a\n\nRefs E1-S1'
  local before; before="$(git -C "$REPO" rev-parse HEAD; git -C "$REPO" for-each-ref; git -C "$REPO" worktree list)"
  _run
  [ "$status" -eq 0 ] || return 1
  [ "$before" = "$(git -C "$REPO" rev-parse HEAD; git -C "$REPO" for-each-ref; git -C "$REPO" worktree list)" ] || return 1
  [ -z "$(git -C "$REPO" status --porcelain)" ] || return 1
  [ -z "$(ls -A "$TMPDIR")" ] || { ls -A "$TMPDIR"; return 1; }
}
