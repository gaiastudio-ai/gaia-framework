#!/usr/bin/env bats
# no-leaked-ids-in-changed-files.bats — the guard that reads the lines a change
# adds to published shell scripts, documentation pages and changelogs.
#
# Every case builds a temporary git repository with a base and a head commit.
# Identifiers are made up and assembled at run time, so this file holds none.

load 'test_helper.bash'

setup() {
  common_setup
  unset GITHUB_BASE_REF GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
  export HOME="$TEST_TMP/home" TMPDIR="$TEST_TMP/tmp"
  export GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TMPDIR"
  git config --global user.name "Test"
  git config --global user.email "test@example.invalid"
  git config --global commit.gpgsign false

  GUARD="$SCRIPTS_DIR/check-changed-published-ids.sh"
  WORKFLOW="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/.github/workflows/plugin-ci.yml"

  # Made-up identifiers, joined from parts.
  local dash="-"
  KEY="E901${dash}S42"
  OLD_KEY="E902${dash}S7"
  FUNC="FR${dash}9001"
  NONFUNC="NFR${dash}9002"
  SEC="SR${dash}9003"
  SAMPLE="E3${dash}S7"

  REPO="$TEST_TMP/repo"
  SCRIPTS="plugins/gaia/scripts"
  SH="$SCRIPTS/tool.sh"
  PAGE="documentation/guide/page.html"
  mkdir -p "$REPO/plugins/gaia/scripts" "$REPO/documentation/guide"
  git -C "$REPO" init -q
  git -C "$REPO" symbolic-ref HEAD refs/heads/trunk
  printf '%s\n' '#!/bin/sh' "# old $OLD_KEY" 'echo one' 'echo two' 'echo three' > "$REPO/$SH"
  printf '%s\n' '<html>' "<p>old $OLD_KEY</p>" '</html>' > "$REPO/$PAGE"
  printf '%s\n' '# Changelog' "- old $OLD_KEY" > "$REPO/CHANGELOG.md"
  printf '%s\n' '# Changelog' "- old $OLD_KEY" > "$REPO/plugins/gaia/CHANGELOG.md"
  commit base
  BASE="$(git -C "$REPO" rev-parse HEAD)"
}

teardown() { common_teardown; }

commit() {
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "$1"
}

# add FILE LINE... — append lines to a file, creating it when needed.
add() {
  local f="$REPO/$1"; shift
  mkdir -p "$(dirname "$f")"
  printf '%s\n' "$@" >> "$f"
}

# guard ARG... — run the guard on the temporary repository.
guard() { run bash "$GUARD" --repo "$REPO" "$@"; }

has_line() { grep -qxF -- "$1" <<<"$output"; }

assert_clean() {
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: no internal identifier in $1 added line(s)"* ]]
}

assert_cannot_scan() {
  [ "$status" -eq 2 ]
  [[ "$output" == *"ERROR: $1"* ]]
}

# --- What is reported -------------------------------------------------------

@test "a story key added to a published shell script is reported with file and line" {
  add "$SH" "# see $KEY"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$SH:6: $KEY"
}

@test "a requirement id added to a documentation page is reported with file and line" {
  add "$PAGE" "<p>$FUNC</p>" "<p>$NONFUNC</p>" "<p>$SEC</p>"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$PAGE:4: $FUNC"
  has_line "$PAGE:5: $NONFUNC"
  has_line "$PAGE:6: $SEC"
  [[ "$output" == *"FAIL: 3 internal identifier(s)"* ]]
}

@test "identifiers added to either changelog are reported" {
  add CHANGELOG.md "- change ($KEY)"
  add plugins/gaia/CHANGELOG.md "- change ($SEC)"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "CHANGELOG.md:3: $KEY"
  has_line "plugins/gaia/CHANGELOG.md:3: $SEC"
}

@test "every identifier on an added line is reported, also in a new file whose name has spaces" {
  add "plugins/gaia/skills/a b/run me.sh" "# $KEY, $FUNC"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "plugins/gaia/skills/a b/run me.sh:1: $KEY"
  has_line "plugins/gaia/skills/a b/run me.sh:1: $FUNC"
}

@test "a leak is still reported when user git settings or attributes would hide the diff" {
  git -C "$REPO" config diff.noprefix true
  git -C "$REPO" config color.ui always
  git -C "$REPO" config diff.external true
  add .gitattributes '*.html -diff'
  add "$PAGE" "<p>$KEY</p>"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$PAGE:4: $KEY"
}

@test "an added line that looks like a diff header does not hide the lines after it" {
  add "$SH" '++ b/notes.txt' "# $KEY"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$SH:7: $KEY"
}

# --- What is not reported ---------------------------------------------------

@test "regex character classes, placeholders and printf formats are not reported" {
  add "$SH" \
    "grep -E 'E[0-9]+-S[0-9]+'" \
    "grep -E '${KEY}[0-9]*'" \
    "grep -E 'N?FR-[0-9]+'" \
    'echo "{story_key}"' \
    "printf 'E%s-S%s' 1 2" \
    "printf 'FR-%03d' 1" \
    "printf '${FUNC}%d' 1"
  commit head
  guard --base "$BASE"
  assert_clean 7
}

@test "a real identifier on the same line as a pattern is still reported" {
  add "$SH" "grep -E 'E[0-9]+-S[0-9]+' # {story_key} $KEY"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$SH:6: $KEY"
  [[ "$output" == *"FAIL: 1 internal identifier(s)"* ]]
}

@test "words that only contain an identifier shape are not reported" {
  add "$SH" "# BAS${KEY} X${FUNC} U${SEC}"
  commit head
  guard --base "$BASE"
  assert_clean 1
}

@test "fixture files, the guard itself and unpublished file types are not read" {
  add plugins/gaia/tests/fixtures/x/run.sh "# $KEY"
  add plugins/gaia/scripts/check-changed-published-ids.sh "# $KEY"
  add tools/run.sh "# $KEY"
  add plugins/gaia/notes.txt "$KEY"
  commit head
  guard --base "$BASE"
  assert_clean 0
}

@test "identifiers published before the change are not reported" {
  add "$SH" 'echo four'
  add "$PAGE" '<p>new</p>'
  add CHANGELOG.md '- new'
  add plugins/gaia/CHANGELOG.md '- new'
  commit head
  guard --base "$BASE"
  assert_clean 4
}

@test "a line moved unchanged is not reported, but a second copy of it is" {
  printf '%s\n' '#!/bin/sh' 'echo one' 'echo two' 'echo three' "# old $OLD_KEY" > "$REPO/$SH"
  commit moved
  guard --base "$BASE"
  assert_clean 1

  add "$SH" "# old $OLD_KEY"
  commit copied
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL: 1 internal identifier(s)"* ]]
}

@test "the sample story key is allowed on documentation pages only" {
  add "$PAGE" "<code>/gaia-dev-story $SAMPLE</code>"
  commit page
  guard --base "$BASE"
  assert_clean 1

  add "$SH" "# $SAMPLE"
  commit script
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$SH:6: $SAMPLE"
}

@test "every allowed identifier is limited to documentation pages and has a reason" {
  local part="$TEST_TMP/allowed.sh" path id reason count=0
  # Take the list function out of the guard and call it on its own.
  { grep -E '^SAMPLE_(EPIC|STORY)=' "$GUARD"
    sed -n '/^allowed_identifiers() {$/,/^}$/p' "$GUARD"; } > "$part"
  # shellcheck disable=SC1090
  . "$part"
  allowed_identifiers > "$TEST_TMP/allowed.txt"
  while read -r path id reason; do
    count=$((count + 1))
    [ "$path" = "documentation/" ]
    [ "$id" = "$SAMPLE" ]
    [ "${#reason}" -ge 20 ]
  done < "$TEST_TMP/allowed.txt"
  [ "$count" -eq 1 ]
}

@test "an allowed identifier without a written reason stops the scan" {
  local copy="$TEST_TMP/guard.sh"
  sed 's/ the sample key every.*$//' "$GUARD" > "$copy"
  if cmp -s "$GUARD" "$copy"; then false; fi
  add "$SH" 'echo four'
  commit head
  run bash "$copy" --repo "$REPO" --base "$BASE"
  assert_cannot_scan "the scan failed: an allowed identifier has no written reason"
}

# --- Removals and renames ---------------------------------------------------

@test "a change that only removes lines reports nothing" {
  printf '%s\n' '#!/bin/sh' 'echo one' > "$REPO/$SH"
  git -C "$REPO" rm -q "$PAGE"
  commit head
  guard --base "$BASE"
  assert_clean 0
}

@test "a renamed file reports nothing for its unchanged lines" {
  git -C "$REPO" mv "$SH" "$SCRIPTS/renamed.sh"
  git -C "$REPO" mv "$PAGE" documentation/renamed.html
  commit head
  guard --base "$BASE"
  assert_clean 0
}

@test "a file renamed into the published tree reports only its added lines" {
  local moved="$SCRIPTS/run.sh"
  add tools/run.sh '#!/bin/sh' "# old $OLD_KEY" 'echo one' 'echo two' 'echo three'
  commit outside
  BASE="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" mv tools/run.sh "$moved"
  add "$moved" "# $KEY"
  commit head
  guard --base "$BASE"
  [ "$status" -eq 1 ]
  has_line "$moved:6: $KEY"
  [[ "$output" == *"FAIL: 1 internal identifier(s) in 1 added line(s)"* ]]
}

# --- Which commits are compared ---------------------------------------------

@test "a pull request is compared with the merge-base of its target branch" {
  # The target branch moves on after the branch point and drops a line. Compared
  # with its tip instead of the merge-base, that line would look added.
  git -C "$REPO" checkout -q -b feature
  add "$SH" "# $KEY"
  commit feature
  git -C "$REPO" checkout -q trunk
  printf '%s\n' '# Changelog' > "$REPO/CHANGELOG.md"
  commit target
  git -C "$REPO" update-ref refs/remotes/origin/staging trunk
  git -C "$REPO" checkout -q feature

  export GITHUB_BASE_REF=staging
  guard
  [ "$status" -eq 1 ]
  has_line "$SH:6: $KEY"
  [[ "$output" == *"FAIL: 1 internal identifier(s)"* ]]
}

@test "a merged commit can be checked against its first parent" {
  add "$SH" "# $KEY"
  commit merged
  local merged
  merged="$(git -C "$REPO" rev-parse HEAD)"
  add "$PAGE" "<p>$FUNC</p>"
  commit later
  # An explicit base wins over the pull request's target branch.
  export GITHUB_BASE_REF=absent
  guard --base "${merged}^1" --head "$merged"
  [ "$status" -eq 1 ]
  has_line "$SH:6: $KEY"
  [[ "$output" == *"FAIL: 1 internal identifier(s)"* ]]
}

@test "the guard fails and names the cause when it has no usable base" {
  add "$SH" 'echo four'
  commit head
  guard
  assert_cannot_scan "no base commit"
  guard --base ""
  assert_cannot_scan "--base was given an empty value"
  guard --base no-such-commit
  assert_cannot_scan "cannot resolve the base commit: no-such-commit"
  guard --base "$BASE" --head no-such-commit
  assert_cannot_scan "cannot resolve the head commit: no-such-commit"
  guard --base HEAD
  assert_cannot_scan "base and head are the same commit"
  export GITHUB_BASE_REF=staging
  guard
  assert_cannot_scan "cannot resolve the target branch origin/staging"
}

@test "the guard fails when the history needed for the merge-base is missing" {
  git -C "$REPO" checkout -q --orphan unrelated
  commit unrelated
  git -C "$REPO" update-ref refs/remotes/origin/staging trunk
  export GITHUB_BASE_REF=staging
  guard
  assert_cannot_scan "no merge-base between HEAD and origin/staging"
}

@test "the guard fails when the diff fails or the directory is not a repository" {
  add "$SH" "# $KEY"
  commit head
  # Remove one blob the diff has to read.
  local blob
  blob="$(git -C "$REPO" rev-parse "HEAD:$SH")"
  rm -f "$REPO/.git/objects/${blob:0:2}/${blob:2}"
  guard --base "$BASE"
  assert_cannot_scan "git diff failed"

  mkdir -p "$TEST_TMP/plain"
  run env GIT_CEILING_DIRECTORIES="$TEST_TMP" bash "$GUARD" --repo "$TEST_TMP/plain" --base "$BASE"
  assert_cannot_scan "not a git work tree"
}

# --- CI wiring --------------------------------------------------------------

@test "pull request CI runs the guard with full history and fails on a finding" {
  [ -f "$GUARD" ]
  local job
  job="$(awk '/^  published-id-guard:$/ { on = 1; print; next }
              on && /^  [A-Za-z0-9_-]+:/ { exit }
              on' "$WORKFLOW" | sed '/^ *#/d')"
  grep -qE '^ +fetch-depth: 0$' <<<"$job"
  grep -qE '^ +run: bash plugins/gaia/scripts/check-changed-published-ids\.sh$' <<<"$job"
  ! grep -qE 'continue-on-error|^ +if:|\|\| *true' <<<"$job" || false
}
