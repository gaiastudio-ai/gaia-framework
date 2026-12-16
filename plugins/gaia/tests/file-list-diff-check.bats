#!/usr/bin/env bats
# file-list-diff-check.bats — unit tests for plugins/gaia/scripts/file-list-diff-check.sh
# Covers divergence detection, heading level (H2/H3) acceptance, and edge cases.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/file-list-diff-check.sh"
  STORY="$TEST_TMP/E65-S1-story.md"
}
teardown() { common_teardown; }

write_story_with_filelist() {
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

## File List

- `gaia-public/plugins/gaia/scripts/a.ts`
- `gaia-public/plugins/gaia/scripts/c.ts`

## Other
EOF
}

write_story_no_filelist() {
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

## Dev Notes
nothing here
EOF
}

write_story_empty_filelist() {
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

## File List

## Dev Notes
EOF
}

# Create a fake git repo with two files modified in a feature branch
init_git_repo() {
  cd "$TEST_TMP"
  git init -q .
  git config user.email test@example.com
  git config user.name test
  mkdir -p gaia-public/plugins/gaia/scripts
  echo orig > gaia-public/plugins/gaia/scripts/a.ts
  echo orig > gaia-public/plugins/gaia/scripts/b.ts
  git add -A
  git commit -q -m "init"
  git checkout -q -b feat/E65-S1
  echo changed > gaia-public/plugins/gaia/scripts/a.ts
  echo new > gaia-public/plugins/gaia/scripts/b.ts
  git commit -aq -m "feat: changes"
}

@test "file-list-diff-check.sh: --help exits 0" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"file-list-diff-check.sh"* ]]
}

@test "File List lists a.ts; git diff shows a.ts + b.ts -> emits divergence Warning naming b.ts" {
  init_git_repo
  write_story_with_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" == *"divergence"* ]] || [[ "$output" == *"Warning"* ]]
  [[ "$output" == *"b.ts"* ]]
}

@test "not in a git repo -> stderr 'git diff unavailable'; exit 0" {
  cd "$TEST_TMP"   # no git init
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"git diff unavailable"* ]]
}

@test "missing File List section -> divergence Warning reason=no-file-list" {
  init_git_repo
  write_story_no_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" == *"no-file-list"* ]]
}

@test "empty File List section -> divergence Warning reason=empty-file-list" {
  init_git_repo
  write_story_empty_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" == *"empty-file-list"* ]] || [[ "$output" == *"no-file-list"* ]]
}

@test "file-list-diff-check.sh: missing --story-file -> exit 1" {
  run "$SCRIPT"
  [ "$status" -ne 0 ]
}

@test "file-list-diff-check.sh: paths with spaces don't crash" {
  init_git_repo
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---

## File List

- `path with spaces/foo bar.ts`

EOF
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
}

# ---------- H3 File List heading (story-template.md canonical format) ----------

write_story_h3_filelist() {
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

## Dev Agent Record

### File List

- `gaia-public/plugins/gaia/scripts/a.ts`
- `gaia-public/plugins/gaia/scripts/c.ts`

## Findings
EOF
}

write_story_h3_empty_filelist() {
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

## Dev Agent Record

### File List

## Findings
EOF
}

@test "H3 File List with listed files reports ok or divergence, not no-file-list" {
  init_git_repo
  write_story_h3_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  # Must NOT report no-file-list; the heading was found.
  [[ "$output" != *"no-file-list"* ]]
}

@test "H3 File List entries are parsed: divergence names missing file" {
  init_git_repo
  write_story_h3_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  # b.ts is in git diff but not in the File List.
  [[ "$output" == *"b.ts"* ]]
  [[ "$output" == *"divergence"* ]]
}

@test "H3 empty File List reports empty-file-list" {
  init_git_repo
  write_story_h3_empty_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" == *"empty-file-list"* ]]
}

@test "H3 File List section ends at next H2 heading" {
  # The section body between ### File List and ## Findings must not leak
  # into the Findings section.
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

### File List

- `real-file.ts`

## Findings

- `not-a-file.ts` — this is a finding, not a file entry
EOF
  init_git_repo
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  # The finding entry must NOT appear as a file-list entry.
  [[ "$output" != *"not-a-file.ts"* ]] || {
    # If it appears, it should be in extra_in_file_list, not missing.
    echo "FAIL: not-a-file.ts leaked from Findings into File List" >&2
    false
  }
}

@test "H3 File List section ends at next H3 heading" {
  # An H3 section ends at the next heading of the same level.
  cat > "$STORY" <<'EOF'
---
key: E65-S1
---
# Title

### File List

- `real-file.ts`

### Completion Notes

- `completion-note.ts` — not a file entry
EOF
  init_git_repo
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" != *"completion-note.ts"* ]] || {
    echo "FAIL: completion-note.ts leaked from next H3 into File List" >&2
    false
  }
}

@test "H2 File List still works as before (backward compatibility)" {
  init_git_repo
  write_story_with_filelist
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" == *"divergence"* ]]
  [[ "$output" == *"b.ts"* ]]
}

# --- Diff base without a remote ---

# _solo_repo_on <branch>: no remote; a.ts and b.ts committed on <branch>.
_solo_repo_on() {
  cd "$TEST_TMP"
  git init -q -b "$1" .
  git config user.email test@example.com
  git config user.name test
  mkdir -p gaia-public/plugins/gaia/scripts
  echo one > gaia-public/plugins/gaia/scripts/a.ts
  echo two > gaia-public/plugins/gaia/scripts/b.ts
  git add -A && git commit -q -m init
}

# _failing_remote_git: a git wrapper whose `git remote` read fails.
_failing_remote_git() {
  local real
  real="$(command -v git)"
  mkdir -p "$BATS_TEST_TMPDIR/failgit"
  cat > "$BATS_TEST_TMPDIR/failgit/git" <<SH
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = remote ]; then echo "fatal: injected remote read failure" >&2; exit 128; fi
done
exec "$real" "\$@"
SH
  chmod +x "$BATS_TEST_TMPDIR/failgit/git"
}

@test "no remote, local main: divergence is computed against the local branch" {
  _solo_repo_on main
  git checkout -q -b feat/story
  echo changed > gaia-public/plugins/gaia/scripts/a.ts
  echo new > gaia-public/plugins/gaia/scripts/c.ts
  git add -A && git commit -q -m change
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *"base ref not found"* ]]
  # a.ts and c.ts are listed and changed against main; b.ts is unchanged.
  [[ "$output" == *'"extra_in_file_list":[]'* ]]
  [[ "$output" != *"b.ts"* ]]
}

@test "a tag with the base branch's name does not hide changed files" {
  _solo_repo_on main
  git checkout -q -b feat/story
  echo changed > gaia-public/plugins/gaia/scripts/a.ts
  echo changed > gaia-public/plugins/gaia/scripts/b.ts
  git add -A && git commit -q -m change
  git tag main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$output" == *"file-list-divergence"* ]]
  [[ "$output" == *"b.ts"* ]]
}

@test "no remote and no integration branch: all tracked files at HEAD are compared" {
  _solo_repo_on unusual-name
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
  [[ "$output" == *"file-list-divergence"* ]]
  [[ "$output" == *"b.ts"* ]]
}

@test "committed files on a checked-out main are not hidden by main being its own base" {
  _solo_repo_on main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
  [[ "$output" == *"b.ts"* ]]
}

@test "a detached checkout at the main tip does not use main as its base" {
  _solo_repo_on main
  git checkout -q --detach main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
  [[ "$output" == *"b.ts"* ]]
}

@test "an explicit base that is checked out is not compared with itself" {
  _solo_repo_on main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --base main --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"all tracked files present at HEAD"* ]]
  [[ "$output" == *"b.ts"* ]]
}

@test "remote present but no base ref: the check is still skipped with a warning" {
  _solo_repo_on unusual-name
  git init --bare -q "$BATS_TEST_TMPDIR/empty-remote.git"
  git remote add origin "$BATS_TEST_TMPDIR/empty-remote.git"
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"base ref not found"* ]]
}

@test "a failed remote read skips the check instead of widening the scope" {
  _solo_repo_on unusual-name
  write_story_with_filelist
  _failing_remote_git
  PATH="$BATS_TEST_TMPDIR/failgit:$PATH" \
    run --separate-stderr "$SCRIPT" --story-file "$STORY" --repo "$TEST_TMP"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"cannot read the repository remotes"* ]]
  [[ "$stderr" != *"all tracked files present at HEAD"* ]]
  [[ "$output" != *"file-list-divergence"* ]]
}

# --- Explicit base given as a qualified reference ---

# _staging_behind_main: origin has staging and main; main has one more commit
# that changes b.ts. The story branch starts from main and changes a.ts. The
# repository sits in its own directory so the story file stays untracked
# outside it.
_staging_behind_main() {
  git init -q --bare "$BATS_TEST_TMPDIR/origin.git"
  git init -q -b main "$TEST_TMP/repo"
  cd "$TEST_TMP/repo"
  git config user.email test@example.com
  git config user.name test
  mkdir -p gaia-public/plugins/gaia/scripts
  echo one > gaia-public/plugins/gaia/scripts/a.ts
  echo two > gaia-public/plugins/gaia/scripts/b.ts
  git add -A && git commit -q -m init
  git branch staging
  echo main-only > gaia-public/plugins/gaia/scripts/b.ts
  git commit -qam main-only
  git remote add origin "$BATS_TEST_TMPDIR/origin.git"
  git push -q origin main staging
  git fetch -q origin
  git checkout -q -b feat/story
  echo changed > gaia-public/plugins/gaia/scripts/a.ts
  git commit -qam story
}

_STAGING_DIVERGENCE='{"warning":"file-list-divergence","reason":"divergence","missing_from_file_list":["gaia-public/plugins/gaia/scripts/b.ts"],"extra_in_file_list":["gaia-public/plugins/gaia/scripts/c.ts"]}'

@test "--base origin/staging compares against staging, not a different main" {
  _staging_behind_main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --base origin/staging --repo "$TEST_TMP/repo"
  [ "$status" -eq 0 ]
  [ "$output" = "$_STAGING_DIVERGENCE" ]
}

@test "--base refs/remotes/origin/staging compares against that exact ref" {
  _staging_behind_main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" \
    --base refs/remotes/origin/staging --repo "$TEST_TMP/repo"
  [ "$status" -eq 0 ]
  [ "$output" = "$_STAGING_DIVERGENCE" ]
}

@test "--base refs/heads/staging compares against the local branch" {
  _staging_behind_main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" \
    --base refs/heads/staging --repo "$TEST_TMP/repo"
  [ "$status" -eq 0 ]
  [ "$output" = "$_STAGING_DIVERGENCE" ]
}

@test "a qualified base that does not exist skips the check instead of using another branch" {
  _staging_behind_main
  write_story_with_filelist
  run --separate-stderr "$SCRIPT" --story-file "$STORY" --base origin/release --repo "$TEST_TMP/repo"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"base ref not found: refs/remotes/origin/release"* ]]
  [ -z "$output" ]
}

@test "a tag or commit given as the base is reported as unsupported, not replaced" {
  _staging_behind_main
  git tag v1 staging
  write_story_with_filelist
  for base in v1 refs/tags/v1 "$(git rev-parse staging)"; do
    run --separate-stderr "$SCRIPT" --story-file "$STORY" --base "$base" --repo "$TEST_TMP/repo"
    [ "$status" -eq 0 ]
    [[ "$stderr" == *"unsupported base"* ]]
    [ -z "$output" ]
  done
}

# ---------- trailing status annotations on File List entries ----------

@test "File List entries annotated (modified)/(new) match the diff paths: no divergence" {
  init_git_repo
  cat > "$STORY" <<'EOF2'
# Title

## File List

- `gaia-public/plugins/gaia/scripts/a.ts` (modified)
- `gaia-public/plugins/gaia/scripts/b.ts` (new)

## Other
EOF2
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  # The story fixture itself is untracked in the test repo, so only the
  # annotated paths are checked here.
  [[ "$output" == *'"extra_in_file_list":[]'* ]]
  [[ "$output" != *"scripts/a.ts"* ]]
  [[ "$output" != *"scripts/b.ts"* ]]
}

@test "an annotated entry absent from the diff is reported by its bare path" {
  init_git_repo
  cat > "$STORY" <<'EOF2'
## File List

- `gaia-public/plugins/gaia/scripts/a.ts` (modified)
- `gaia-public/plugins/gaia/scripts/b.ts` (new)
- `gaia-public/plugins/gaia/scripts/gone.ts` (deleted)
EOF2
  run "$SCRIPT" --story-file "$STORY" --base main
  [ "$status" -eq 0 ]
  [[ "$output" == *'"extra_in_file_list":["gaia-public/plugins/gaia/scripts/gone.ts"]'* ]]
  [[ "$output" != *"scripts/a.ts"* ]]
  [[ "$output" != *"scripts/b.ts"* ]]
  [[ "$output" != *"(deleted)"* ]]
}
