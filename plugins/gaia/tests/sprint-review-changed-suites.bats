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
  STATE="$TEST_TMP/.gaia/state"
  STORIES="$TEST_TMP/.gaia/artifacts/implementation-artifacts"
  RECORDER="$SRC_ROOT/plugins/gaia/skills/gaia-qa-tests/scripts/record-ac-evidence.sh"
  # Made-up story keys, put together here.
  E=E1
  S1="$E-S1" S2="$E-S2" S3="$E-S3" S9="$E-S9"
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

# Commit a change to one script; its hash goes to C.
_change_c() { _change "$1" "$2"; C="$(git -C "$REPO" rev-parse HEAD)"; }

_story_dir() { # <key> [<slug>]
  local dir="$STORIES/epic-one/$1-${2:-a-story}"
  mkdir -p "$dir"
  printf -- '---\nkey: "%s"\n---\n\n- [ ] **AC1:** Given a, when b, then c.\n' "$1" > "$dir/story.md"
  printf '%s\n' "$dir"
}

# Record merged commits for a story with the real evidence writer. Its `gh` is
# a stub that reports every run as passed and every pull request as merged.
_evidence() { # <key> <merged commit>...
  local dir sha
  dir="$(_story_dir "$1")"
  shift
  cat > "$TEST_TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
case "$2" in
  */jobs\?*) echo '{"total_count":1,"jobs":[{"name":"tests","conclusion":"success"}]}' ;;
  */pulls/*) printf '{"merged":true,"head":{"sha":"%s"},"merge_commit_sha":"%s"}\n' "$MERGED" "$MERGED" ;;
  *) printf '{"id":7,"run_attempt":1,"status":"completed","conclusion":"success","head_sha":"%s"}\n' "$MERGED" ;;
esac
STUB
  chmod +x "$TEST_TMP/bin/gh"
  for sha in "$@"; do
    MERGED="$sha" bash "$RECORDER" --story-file "$dir/story.md" --ac AC1 --kind ci-run \
      --platform github --repository acme/widgets --pull-request 3 --run-id 7 --attempt 1 \
      --job tests > "$TEST_TMP/recorder.out" 2>&1 || { cat "$TEST_TMP/recorder.out"; return 1; }
  done
}

# The run was refused with this text, and no suite ran.
_refused() {
  [ "$status" -eq 2 ] || { echo "status $status"; echo "$output"; return 1; }
  _has "ERROR: "
  _has "$1"
  [ ! -e "$BATS_LOG" ] || { echo "a suite ran"; return 1; }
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

# --- --commit: name the commit of a story whose message does not name it ---

@test "--commit makes the suites of an unnamed commit run" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a (#12)'
  _run
  _refused "no commit names these done stories: $S1"
  _run --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$BATS_LOG")" = "plugins/gaia/tests/alpha.bats" ] || return 1
  if grep -q "$S1: no commit" <<< "$output"; then echo "$output"; return 1; fi
}

@test "--commit works from an abbreviated hash, also when a branch has that name" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  git -C "$REPO" branch "$(printf '%.8s' "$C")" HEAD~1
  _run --commit "$S1=$(printf '%.8s' "$C")"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "$S1: commit $C"
  _has "alpha.bats"
}

@test "--commit can be repeated, for several stories and for one story" {
  _sprint sprint-7 review "$S1" "$S2"
  local a b
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'; a="$C"
  _change_c "$SCRIPTS/beta.sh" 'fix: b'; b="$C"
  _change_c "$SCRIPTS/gamma.sh" 'fix: c'
  _run --commit "$S1=$a" --commit "$S1=$b" --commit "$S2=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(LC_ALL=C sort "$BATS_LOG" | tr '\n' ' ')" = "plugins/gaia/tests/alpha.bats plugins/gaia/tests/beta.bats plugins/gaia/tests/gamma.bats " ] \
    || { cat "$BATS_LOG"; return 1; }
  _has "3 commits given with --commit, 3 of them not proven"
}

@test "--commit adds to the commits that name the story, each commit once" {
  local named
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"; named="$C"
  _change_c "$SCRIPTS/beta.sh" 'fix: b'
  _run --commit "$S1=$C" --commit "$S1=$C" --commit "$S1=$named"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(LC_ALL=C sort "$BATS_LOG" | tr '\n' ' ')" = "plugins/gaia/tests/alpha.bats plugins/gaia/tests/beta.bats " ] || return 1
  [ "$(grep -c "$S1: commit $C" <<< "$output")" -eq 1 ] || { echo "$output"; return 1; }
  [ "$(grep -c "$S1: commit $named" <<< "$output")" -eq 1 ] || { echo "$output"; return 1; }
  _has "2 commits given with --commit, 1 of them not proven"
}

@test "the refusal for unnamed done stories still lists the stories without --commit" {
  _sprint sprint-7 review "$S1" "$S3"
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _run --commit "$S1=$C"
  _refused "no commit names these done stories: $S3."
}

@test "--commit takes the change of a merge against its first parent" {
  git -C "$REPO" checkout -q -b side
  _change "$SCRIPTS/alpha.sh" 'fix: a'
  git -C "$REPO" checkout -q -
  _change "$SCRIPTS/beta.sh" 'fix: b'
  git -C "$REPO" merge -q --no-ff -m 'merge side' side
  _run --commit "$S1=$(git -C "$REPO" rev-parse HEAD)"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(cat "$BATS_LOG")" = "plugins/gaia/tests/alpha.bats" ] || { cat "$BATS_LOG"; return 1; }
}

@test "--commit without a key or a commit is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  local v
  for v in "$S1" "$C" "=$C" "$S1=" "="; do
    _run --commit "$v"
    _refused "--commit $v: "
    _has "<key>=<commit>"
  done
  _run --commit ""
  _refused "<key>=<commit>"
}

@test "--commit for a story outside the sprint under review is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  _run --commit "$S9=$C"
  _refused "--commit $S9=$C: $S9 is not a story of sprint-7"
  # A value that spans lines must not slip past the comparison.
  _run --commit "$S9"$'\n'"$S1=$C"
  _refused "is not a story key"
}

@test "--commit with a commit that does not exist is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  local none=1111111111111111111111111111111111111111
  _run --commit "$S1=$none"
  _refused "--commit $S1=$none: there is no such commit"
}

@test "--commit with a name instead of a hash is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  _run --commit "$S1=HEAD"
  _refused "--commit $S1=HEAD: not a commit hash"
}

@test "--commit with the hash of a file is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  local blob; blob="$(git -C "$REPO" rev-parse HEAD:README.md)"
  _run --commit "$S1=$blob"
  _refused "--commit $S1=$blob: there is no such commit"
}

@test "--commit with an ambiguous hash is refused" {
  # Many commits in one go, so that two of them share their first four digits.
  local i twin
  for i in $(seq 1 1500); do
    printf 'commit refs/heads/many\ncommitter t <t@example.invalid> %s +0000\ndata 0\n\n' "$((1000000000 + i))"
  done | git -C "$REPO" fast-import --quiet
  twin="$(git -C "$REPO" log --format=%H many | cut -c1-4 | LC_ALL=C sort | uniq -d | sed -n 1p)"
  [ -n "$twin" ] || { echo "no two commits share four digits"; return 1; }
  git -C "$REPO" merge -q --allow-unrelated-histories -m 'merge many' many
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  _run --commit "$S1=$twin"
  _refused "--commit $S1=$twin: the hash is ambiguous"
}

@test "--commit with a commit outside the history of the head is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  git -C "$REPO" checkout -q -b side
  _change_c "$SCRIPTS/beta.sh" 'fix: b'
  git -C "$REPO" checkout -q -
  _run --commit "$S1=$C"
  _refused "--commit $S1=$C: the commit is not in the history of $(git -C "$REPO" rev-parse HEAD)"
}

@test "--commit with a commit that names only other stories is refused" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Refs $S9"
  _run --commit "$S1=$C"
  _refused "--commit $S1=$C: the commit names only other stories: $S9"
}

@test "a commit that names this story and another one is proven" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Refs $S9, $S1"
  _run --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "1 commit given with --commit, 0 of them not proven"
  # Keys of another form are known from the sprint file.
  _sprint sprint-7 review ab-one ab-two
  _change_c "$SCRIPTS/alpha.sh" $'fix: a\n\nStory: ab-one'
  _run --commit "ab-one=$C" --no-commit ab-two
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "1 commit given with --commit, 0 of them not proven"
  mv "$BATS_LOG" "$BATS_LOG.first"
  _run --commit "ab-two=$C"
  _refused "the commit names only other stories: ab-one"
}

@test "a story key in the text or an issue number does not contradict --commit" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a, a follow-up to $S9"$'\n\n'"Refs #12"
  _run --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "not proven"
}

@test "--commit is refused when the evidence records another merged commit" {
  local other
  _change_c "$SCRIPTS/beta.sh" 'fix: b'; other="$C"
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _evidence "$S1" "$other"
  _run --commit "$S1=$C"
  _refused "--commit $S1=$C: "
  _has "ac-evidence.json"
  _has "$other"
}

@test "a merged commit outside the history of the head is no evidence" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  # One is unknown here, as from another repository; one was never merged here.
  git -C "$REPO" checkout -q -b side
  _change README.md 'docs: r'
  _evidence "$S1" 2222222222222222222222222222222222222222 "$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" checkout -q -
  _run --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "1 commit given with --commit, 1 of them not proven"
  _run --no-commit "$S1"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
}

@test "each accepted --commit is printed with its subject and its proof" {
  _sprint sprint-7 review "$S1" "$S2" "$S3"
  local a b
  _change_c "$SCRIPTS/alpha.sh" 'fix: the first'; a="$C"
  _change_c "$SCRIPTS/beta.sh" "fix: the second"$'\n\n'"Story: $S2"; b="$C"
  _change_c "$SCRIPTS/gamma.sh" 'fix: the third'
  _evidence "$S1" 2222222222222222222222222222222222222222 "$a"
  _run --commit "$S1=$a" --commit "$S2=$b" --commit "$S3=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "$S1: commit $a \"fix: the first\" (--commit; proven by ac-evidence.json)"
  _has "$S2: commit $b \"fix: the second\" (--commit; proven by its Story or Refs line)"
  _has "$S3: commit $C \"fix: the third\" (--commit; not proven)"
  [ "$(tail -n 1 <<< "$output")" = "sprint-review-changed-suites: 3 commits given with --commit, 1 of them not proven" ] \
    || { echo "$output"; return 1; }
}

@test "the --commit summary is also printed when no suite runs or one fails" {
  local want="sprint-review-changed-suites: 1 commit given with --commit, 1 of them not proven"
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _run --commit "$S1=$C" --list
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$(tail -n 1 <<< "$output")" = "$want" ] || { echo "$output"; return 1; }
  [ ! -e "$BATS_LOG" ] || return 1
  echo "BROKEN" >> "$REPO/plugins/gaia/tests/alpha.bats"
  _commit 'test: break it'
  _run --commit "$S1=$C"
  [ "$status" -eq 1 ] || { echo "$output"; return 1; }
  [ "$(tail -n 1 <<< "$output")" = "$want" ] || { echo "$output"; return 1; }
  _change_c "$SCRIPTS/lonely.sh" 'fix: l'
  _run --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "have no bats suite"
  [ "$(tail -n 1 <<< "$output")" = "$want" ] || { echo "$output"; return 1; }
  _change_c README.md 'docs: r'
  _run --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "no script changed"
  [ "$(tail -n 1 <<< "$output")" = "$want" ] || { echo "$output"; return 1; }
}

@test "--no-commit is refused for a story that a commit names" {
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Refs $S1"
  _run --no-commit "$S1"
  _refused "--no-commit $S1: "
  _has "$C"
}

@test "--no-commit is refused when the evidence records a merged commit" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _evidence "$S1" "$C"
  _run --no-commit "$S1"
  _refused "--no-commit $S1: "
  _has "$C"
  _has "ac-evidence.json"
}

@test "--no-commit and --commit for the same story are refused" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _run --no-commit "$S1" --commit "$S1=$C"
  _refused "--no-commit $S1: "
  _has "$C"
}

@test "evidence that is not valid JSON is an error only when it is needed" {
  local dir bad
  dir="$(_story_dir "$S1")"
  _change_c "$SCRIPTS/alpha.sh" "fix: a"$'\n\n'"Story: $S1"
  for bad in '{"entries": [' '' '[]' '{"schema_version":1}' \
    '{"entries":[{"pr_merged":true,"pr_merge_commit_sha":null}]}'; do
    printf '%s' "$bad" > "$dir/ac-evidence.json"
    _run --commit "$S1=$C"
    _refused "${dir#"$TEST_TMP"}/ac-evidence.json"
    _run --list
    [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  done
  _sprint sprint-7 review "$S1" "$S3"
  dir="$(_story_dir "$S3")"
  echo '{' > "$dir/ac-evidence.json"
  _run --no-commit "$S3"
  _refused "${dir#"$TEST_TMP"}/ac-evidence.json"
}

@test "evidence that cannot be read is an error" {
  local dir; dir="$(_story_dir "$S1")"
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  mkdir "$dir/ac-evidence.json"
  _run --commit "$S1=$C"
  _refused "${dir#"$TEST_TMP"}/ac-evidence.json"
  rmdir "$dir/ac-evidence.json"
  ln -s nowhere "$dir/ac-evidence.json"
  _run --commit "$S1=$C"
  _refused "${dir#"$TEST_TMP"}/ac-evidence.json"
}

@test "two folders for one story are an error" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _story_dir "$S1" one
  _story_dir "$S1" two
  _run --commit "$S1=$C"
  _refused "more than one folder for $S1"
}

@test "the check works when it is passed to bash as text, as the review does" {
  _change_c "$SCRIPTS/alpha.sh" 'fix: a'
  _evidence "$S1" "$C"
  cd "$REPO" || return 1
  run bash -c "$(cat "$RUNNER")" changed-suites --head "$C" --state-dir ../.gaia/state --commit "$S1=$C"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _has "proven by ac-evidence.json"
}
