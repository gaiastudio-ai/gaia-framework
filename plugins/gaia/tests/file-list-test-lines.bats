#!/usr/bin/env bats
# file-list-test-lines.bats
#
# Regression tests: every form of a File List line that names a test file must
# run, for --check-merged and for the QA run.  A refused listed test names
# the line of the story file and the form to write.
#
# The scripts are called by path, so a missing script fails these tests with
# exit 127.  No test here is skipped.

load 'test_helper.bash'
load 'test-automate-check-merged.bash'

# ---------------------------------------------------------------------------
# Shared fixture: one git repo with tests/good.bats (passes) and
# tests/zz.bats (fails).  Built once per file; each @test copies it.
# ---------------------------------------------------------------------------

setup_file() {
  _litter_snapshot_before
  export SHARED_REPO="${BATS_FILE_TMPDIR}/shared-repo"
  mkdir -p "$SHARED_REPO/tests" "$SHARED_REPO/lib"
  printf '#!/usr/bin/env bats\n' > "$SHARED_REPO/tests/good.bats"
  printf '%s\n' "@""test \"good\" { true; }" >> "$SHARED_REPO/tests/good.bats"
  printf '#!/usr/bin/env bats\n' > "$SHARED_REPO/tests/zz.bats"
  printf '%s\n' "@""test \"zz\" { false; }" >> "$SHARED_REPO/tests/zz.bats"
  printf 'exit 0\n' > "$SHARED_REPO/lib/sum.sh"
  git -C "$SHARED_REPO" init -q
  git -C "$SHARED_REPO" config user.email t@example.com
  git -C "$SHARED_REPO" config user.name t
  git -C "$SHARED_REPO" config commit.gpgsign false
  git -C "$SHARED_REPO" add -A
  git -C "$SHARED_REPO" commit -qm base
}

teardown_file() { _litter_check_after; }

# Override setup: clone the shared repo so each test has its own state.
setup() {
  common_setup
  unset REVIEW_GATE_PROOF_OF_EXECUTION GAIA_SHARED_CONFIG
  CHECK="$SCRIPTS_DIR/../skills/gaia-test-automate/scripts/subcmd-check-merged.sh"
  RUNNER="$SCRIPTS_DIR/review-common/qa-test-runner.sh"
  GATE="$SCRIPTS_DIR/review-gate.sh"
  export GAIA_STATE_DIR="$TEST_TMP/state"
  export IMPLEMENTATION_ARTIFACTS="$TEST_TMP/impl"
  KEY="E$((RANDOM % 900 + 100))-S$((RANDOM % 900 + 100))"
  TREE="$TEST_TMP/tree"
  OUT="$TEST_TMP/out"
  STORY="$IMPLEMENTATION_ARTIFACTS/${KEY}-test.md"
  CONFIG="$TEST_TMP/project-config.yaml"
  RAN="$TEST_TMP/ran"
  mkdir -p "$GAIA_STATE_DIR" "$IMPLEMENTATION_ARTIFACTS" "$RAN" "$OUT"
  git clone -q "$SHARED_REPO" "$TREE"
  git -C "$TREE" config user.email t@example.com
  git -C "$TREE" config user.name t
  git -C "$TREE" config commit.gpgsign false
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  _config
}

teardown() { common_teardown; }

# _config: minimal config with bats.
_config() {
  cat > "$CONFIG" <<YAML
project_path: tree
test_execution:
  tier_1:
    placement: local
    command: "bats tests/"
    timeout_seconds: 60
YAML
}

# _story_with <second line>: File List has tests/good.bats and the given line.
_story_with() {
  _story '- `tests/good.bats`' "$1"
}

# _story_raw: write a story whose body is stdin (for CRLF, fence, two-headings).
_story_raw() {
  {
    printf '%s\n' '---' "template: 'story'" "key: \"$KEY\"" 'status: review' '---' '' "# Story: $KEY" ''
    cat
    printf '%s\n' '' '## Review Gate' '' '| Review | Status | Report |' '|---|---|---|' \
      '| Code Review | UNVERIFIED | — |' '| QA Tests | UNVERIFIED | — |' \
      '| Security Review | UNVERIFIED | — |' '| Test Automation | UNVERIFIED | — |' \
      '| Test Review | UNVERIFIED | — |' '| Performance Review | UNVERIFIED | — |'
  } > "$STORY"
}

# _line_of <text>: the first line number in $STORY that holds the text.
_line_of() {
  local n
  n="$(grep -nF -- "$1" "$STORY" | head -1)" || true
  n="${n%%:*}"
  [ -n "$n" ] || { printf 'could not find "%s" in %s\n' "$1" "$STORY" >&2; return 1; }
  printf '%s' "$n"
}

# _says_where <line_nr> <entry> [elsewhere|pattern|gone]: one line of $output names the
# entry, then the line of the story file, the form and the way out, and nothing between
# them: the text of the story line is never shown.
_says_where() {
  local want="; it stands in line $1 of the story file; write one test per line, its path in backquotes and a note behind it: - \`tests/add.bats\` (run, not changed)"
  case "${3-}" in
    elsewhere|pattern) ;;   # These keep their own advice in front of the line.
    gone) want="$want; restore the file in the checkout, or commit its deletion" ;;
    *) want="$want; correct the path in the File List (written from the top of the repository) and give the test its own line, or remove the mention when it is no test of this story" ;;
  esac
  local found
  found="$(grep -F -- "$want" <<< "$output")" \
    || { printf 'missing "%s" in:\n%s\n' "$want" "$output" >&2; return 1; }
  [[ "${found%%"$want"*}" == *"$2"* ]] \
    || { printf 'the entry "%s" is not named before the line in:\n%s\n' "$2" "$found" >&2; return 1; }
}

# _refused_in_line <line_nr> <entry> [kind]: both runs refuse and name this line, and no
# test ran.
_refused_in_line() {
  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$@" || return 1
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$@" || return 1
  _qa_is '.skipped == true and .suites == []'
}

# _run_form <line>: test one form in both merged and QA modes, always both.
# Prints one line per cell, then fails when any cell did not run.
# When CELL_FILE is set, appends the cell line to that file.
_run_form() {
  local line="$1" m_cell q_cell bad=0

  _story_with "$line"
  _check 2>/dev/null
  case "$status" in
    2) m_cell=ran ;;
    0) m_cell="left out" ;;
    3) m_cell=refused ;;
    *) m_cell="other($status)" ;;
  esac
  _ran_anew

  _story_with "$line"
  _qa 2>/dev/null
  if [ "$status" -eq 0 ] && _qa_is '.suites[0].fail_count == 1' 2>/dev/null; then
    q_cell=ran
  elif [ "$status" -eq 3 ]; then
    q_cell=refused
  elif [ "$status" -eq 0 ]; then
    q_cell="left out"
  else
    q_cell="other($status)"
  fi
  _ran_anew

  local cell_line
  cell_line="$(printf 'cell merged: %s; cell qa: %s; form: %s' "$m_cell" "$q_cell" "$line")"
  printf '%s\n' "$cell_line" >&2
  [ -z "${CELL_FILE:-}" ] || printf '%s\n' "$cell_line" >> "$CELL_FILE"
  [ "$m_cell" = "ran" ] || bad=1
  [ "$q_cell" = "ran" ] || bad=1
  [ "$bad" -eq 0 ] || return 1
}

# ---------------------------------------------------------------------------
# Table-form tests: each of the 20 forms is its own test.
# Every form must run in both modes (ran/ran).
# ---------------------------------------------------------------------------

# --- Backquoted forms: readable by every reader ---

@test "form 1: backquoted path runs in both modes" {
  _run_form '- `tests/zz.bats`'
}

@test "form 2: backquoted path with colon note runs in both modes" {
  _run_form '- `tests/zz.bats`: run'
}

# --- Path without own backquotes, with trailing text ---

@test "form 3: colon note without backquotes runs in both modes" {
  _run_form '- tests/zz.bats: run, not changed'
}

@test "form 4: space note without backquotes runs in both modes" {
  _run_form '- tests/zz.bats run, not changed'
}

@test "form 5: comma after path runs in both modes" {
  _run_form '- tests/zz.bats, run'
}

@test "form 6: dash after path runs in both modes" {
  _run_form '- tests/zz.bats - run'
}

@test "form 7: path with line number runs in both modes" {
  _run_form '- tests/zz.bats:3'
}

@test "form 8: bold path runs in both modes" {
  _run_form '- **tests/zz.bats**'
}

@test "form 9: link target runs in both modes" {
  _run_form '- [zz](tests/zz.bats)'
}

@test "form 10: New-prefix runs in both modes" {
  _run_form '- New: tests/zz.bats: added'
}

# --- Non-dash bullets, no bullet, table row, note behind another file ---

@test "form 11: path and note in one backquote pair runs in both modes" {
  _run_form '- `tests/zz.bats run, not changed`'
}

@test "form 12: numbered list runs in both modes" {
  _run_form '1. `tests/zz.bats`'
}

@test "form 13: plus bullet runs in both modes" {
  _run_form '+ `tests/zz.bats`'
}

@test "form 14: no bullet with backquotes runs in both modes" {
  _run_form '`tests/zz.bats`'
}

@test "form 15: plain path without bullet or backquotes runs in both modes" {
  _run_form 'tests/zz.bats'
}

@test "form 16: table row runs in both modes" {
  _run_form '| `tests/zz.bats` | new |'
}

@test "form 17: found test in a note behind another file runs in both modes" {
  _run_form '- `lib/sum.sh` (tested by tests/zz.bats)'
}

# --- Broken or unusual syntax ---

@test "form 18: closing backquote missing runs in both modes" {
  _run_form '- `tests/zz.bats'
}

@test "form 19: two paths with a comma runs in both modes" {
  _run_form '- lib/sum.sh, tests/zz.bats'
}

@test "form 20: checkbox runs in both modes" {
  _run_form '- [x] tests/zz.bats'
}

# ---------------------------------------------------------------------------
# Message tests: the refusal message names the line, the form to write, and
# the way out.  Each is red until the line/form text is implemented.
# ---------------------------------------------------------------------------

@test "refusal of a missing test names the line, form and way out" {
  local n
  _story_with '- `tests/nowhere.bats`: run'
  n="$(_line_of 'tests/nowhere.bats')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'

  _story_with '- `tests/nowhere.bats`: run'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'
}

@test "refusal message is the same in merged and QA" {
  _story_with '- `tests/nowhere.bats`: run'

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  local merged_part
  merged_part="$(printf '%s\n' "$output" | sed -n 's/.*\(it stands in line.*of this story\).*/\1/p' | head -1)" || true

  _story_with '- `tests/nowhere.bats`: run'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  local qa_part
  qa_part="$(printf '%s\n' "$output" | sed -n 's/.*\(it stands in line.*of this story\).*/\1/p' | head -1)" || true

  [ -n "$merged_part" ] || { printf 'no "it stands in line...of this story" in merged:\n%s\n' "$output" >&2; return 1; }
  [ -n "$qa_part" ] || { printf 'no "it stands in line...of this story" in qa:\n%s\n' "$output" >&2; return 1; }
  [ "$merged_part" = "$qa_part" ] || { printf 'merged vs qa differ:\n  %s\n  %s\n' "$merged_part" "$qa_part" >&2; return 1; }
}

@test "a missing bats file in a note is refused with own-line and remove advice" {
  local n
  _story_with '- `lib/sum.sh` (tested by tests/nowhere.bats)'
  n="$(_line_of 'tests/nowhere.bats')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'

  _story_with '- `lib/sum.sh` (tested by tests/nowhere.bats)'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'
}

# The same entry appears on two lines of the list; the first line is reported.
@test "an entry listed on two lines reports the first line" {
  _story '- `tests/good.bats`' '- `tests/nowhere.bats`: new' '- `tests/nowhere.bats`'
  local n_first n_second
  n_first="$(grep -nF 'tests/nowhere.bats' "$STORY" | head -1)"
  n_first="${n_first%%:*}"
  n_second="$(grep -nF 'tests/nowhere.bats' "$STORY" | tail -1)"
  n_second="${n_second%%:*}"
  [ "$n_first" != "$n_second" ] || { printf 'both on same line\n' >&2; return 1; }

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_first" 'tests/nowhere.bats'

  _story '- `tests/good.bats`' '- `tests/nowhere.bats`: new' '- `tests/nowhere.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_first" 'tests/nowhere.bats'
}

# A longer name on an earlier line does not steal the reported line.
@test "a longer name on an earlier line does not shift the reported line" {
  _story '- `tests/good.bats`' '- `tests/nowhere.bats.orig`' '- `tests/nowhere.bats`'
  local n n_orig
  n="$(grep -nF '`tests/nowhere.bats`' "$STORY" | head -1)"
  n="${n%%:*}"
  n_orig="$(grep -nF 'nowhere.bats.orig' "$STORY" | head -1)"
  n_orig="${n_orig%%:*}"
  [ "$n" != "$n_orig" ] || { printf 'both entries on the same line\n' >&2; return 1; }

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'

  _story '- `tests/good.bats`' '- `tests/nowhere.bats.orig`' '- `tests/nowhere.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'
}

# The same name in text above the File List section is not reported.
@test "the same name above the File List is not reported" {
  {
    printf '%s\n' 'The file tests/nowhere.bats is mentioned here.' ''
    printf '%s\n' '### File List' ''
    printf '%s\n' '- `tests/good.bats`'
    printf '%s\n' '- `tests/nowhere.bats`'
  } | _story_raw
  local n_list
  n_list="$(grep -nF 'tests/nowhere.bats' "$STORY" | tail -1)"
  n_list="${n_list%%:*}"

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_list" 'tests/nowhere.bats'

  {
    printf '%s\n' 'The file tests/nowhere.bats is mentioned here.' ''
    printf '%s\n' '### File List' ''
    printf '%s\n' '- `tests/good.bats`'
    printf '%s\n' '- `tests/nowhere.bats`'
  } | _story_raw
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_list" 'tests/nowhere.bats'
}

# A partial name must not steal the line of a longer name that contains it.
@test "a partial name does not match a longer name on an earlier line" {
  # ab.bats is committed and runs; b.bats is not a file and is refused.
  # The message must name the line of b.bats, not of ab.bats.
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/ab.bats"
  printf '%s\n' "@""test \"ab\" { true; }" >> "$TREE/tests/ab.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm ab
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n_ab n_b
  _story '- `tests/good.bats`' '- `tests/ab.bats`' '- `b.bats`'
  n_ab="$(grep -nF 'tests/ab.bats' "$STORY" | head -1)"
  n_ab="${n_ab%%:*}"
  n_b="$(grep -nF '`b.bats`' "$STORY" | head -1)"
  n_b="${n_b%%:*}"
  [ -n "$n_ab" ] || { printf 'could not find ab.bats\n' >&2; return 1; }
  [ -n "$n_b" ] || { printf 'could not find b.bats\n' >&2; return 1; }
  [ "$n_ab" != "$n_b" ] || { printf 'both on the same line\n' >&2; return 1; }

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_b" 'b.bats'

  _story '- `tests/good.bats`' '- `tests/ab.bats`' '- `b.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_b" 'b.bats'
}

@test "a path prefix does not match a longer path on an earlier line" {
  # old/tests/nowhere.bats is committed; tests/nowhere.bats is not.
  # The message must name the line of tests/nowhere.bats, not of old/tests/nowhere.bats.
  mkdir -p "$TREE/old/tests"
  printf '#!/usr/bin/env bats\n' > "$TREE/old/tests/nowhere.bats"
  printf '%s\n' "@""test \"old\" { true; }" >> "$TREE/old/tests/nowhere.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm old
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n_old n_new
  _story '- `tests/good.bats`' '- `old/tests/nowhere.bats`' '- `tests/nowhere.bats`'
  n_old="$(grep -nF 'old/tests/nowhere.bats' "$STORY" | head -1)"
  n_old="${n_old%%:*}"
  n_new="$(grep -nF '`tests/nowhere.bats`' "$STORY" | head -1)"
  n_new="${n_new%%:*}"
  [ -n "$n_old" ] || { printf 'could not find old/tests/nowhere.bats\n' >&2; return 1; }
  [ -n "$n_new" ] || { printf 'could not find tests/nowhere.bats\n' >&2; return 1; }
  [ "$n_old" != "$n_new" ] || { printf 'both on the same line\n' >&2; return 1; }

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_new" 'tests/nowhere.bats'

  _story '- `tests/good.bats`' '- `old/tests/nowhere.bats`' '- `tests/nowhere.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n_new" 'tests/nowhere.bats'
}

# A name with spaces in one pair of backquotes (a SPAN) is refused with its line.
@test "a name with spaces in backquotes is refused and names the line" {
  _story_with '- `tests/nowhere.bats (run, not changed)`'
  local n
  n="$(_line_of 'tests/nowhere.bats (run')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'

  _story_with '- `tests/nowhere.bats (run, not changed)`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'
}

# The check-worktree mode shows the same message as check-merged.
@test "check-worktree shows the same message as check-merged" {
  local ro="$SCRIPTS_DIR/../skills/gaia-dev-story/scripts/review-order.sh"
  [ -f "$ro" ] || { printf 'review-order.sh not found at %s\n' "$ro" >&2; return 1; }

  # Build a project with a worktree, as test-automate-check-worktree does.
  local proj="$TEST_TMP/proj" wt
  mkdir -p "$proj/.gaia/config" "$proj/.gaia/state" "$proj/code/tests" "$proj/.gaia-worktrees"
  git init -q -b staging "$proj/code"
  git -C "$proj/code" config user.email t@example.invalid
  git -C "$proj/code" config user.name t
  git -C "$proj/code" config commit.gpgsign false
  mkdir -p "$proj/code/tests"
  cp "$TREE/tests/good.bats" "$proj/code/tests/good.bats"
  git -C "$proj/code" add -A
  git -C "$proj/code" commit -qm base
  wt="$proj/.gaia-worktrees/$KEY"
  git -C "$proj/code" worktree add -q "$wt" -b "feat/$KEY-demo" 2>/dev/null
  mkdir -p "$wt/tests" "$wt/src"
  cp "$TREE/tests/good.bats" "$wt/tests/good.bats"
  printf 'echo hello\n' > "$wt/src/alpha.sh"
  git -C "$wt" add -A
  git -C "$wt" commit -qm story
  local wt_head
  wt_head="$(git -C "$wt" rev-parse HEAD)"

  local wt_story="$IMPLEMENTATION_ARTIFACTS/${KEY}-wt.md"
  {
    printf '%s\n' '---' "template: 'story'" "key: \"$KEY\"" 'status: review' '---' '' "# Story: $KEY" '' '### File List' ''
    printf '%s\n' '- `tests/good.bats`' '- `tests/nowhere.bats`'
    printf '%s\n' '' '## Review Gate' '' '| Review | Status | Report | Reviewed SHA |' '|---|---|---|---|'
    local g; for g in 'Code Review' 'QA Tests' 'Security Review' 'Test Automation' 'Test Review' 'Performance Review'; do
      printf '| %s | UNVERIFIED | — | absent |\n' "$g"
    done
  } > "$wt_story"
  local n_wt
  n_wt="$(grep -nF 'tests/nowhere.bats' "$wt_story" | head -1)"
  n_wt="${n_wt%%:*}"

  local wt_config="$proj/.gaia/config/project-config.yaml"
  cat > "$wt_config" <<YAML
project_path: code
dev_story:
  review_before_merge: true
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

  # Run check-merged first to get the message.
  _story_with '- `tests/nowhere.bats`'
  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  local merged_part
  merged_part="$(printf '%s\n' "$output" | sed -n 's/.*\(it stands in line.*of this story\).*/\1/p' | head -1)" || true
  [ -n "$merged_part" ] || { printf 'no message in merged output\n' >&2; return 1; }

  # Run check-worktree via review-order.sh commit-checkout --from-worktree.
  local wt_out="$TEST_TMP/wt-out"
  mkdir -p "$wt_out"
  run env PROJECT_ROOT="$proj" CLAUDE_PROJECT_ROOT="$proj" PROJECT_CONFIG="$wt_config" \
    bash "$ro" commit-checkout --story-key "$KEY" --commit "$wt_head" --from-worktree "$wt" -- \
    bash "$CHECK" "$KEY" --commit "$wt_head" --story-file "$wt_story" --config "$wt_config" \
    --from-worktree "$wt" --code-tree
  local wt_exit="$status"
  local wt_part
  wt_part="$(printf '%s\n' "$output" | sed -n 's/.*\(it stands in line.*of this story\).*/\1/p' | head -1)" || true

  printf 'worktree: exit %s\n' "$wt_exit" >&2
  [ "$wt_exit" -eq 3 ] || { printf 'worktree: exit %s, expected 3\n%s\n' "$wt_exit" "$output" >&2; return 1; }
  [ -n "$wt_part" ] || { printf 'no "it stands in line...of this story" in worktree output:\n%s\n' "$output" >&2; return 1; }
  [ "$merged_part" = "$wt_part" ] || { printf 'merged vs worktree differ:\n  %s\n  %s\n' "$merged_part" "$wt_part" >&2; return 1; }
}

# --- Refusal sites ---

@test "a symlink bats entry is refused in merged, runs in QA" {
  ln -sf zz.bats "$TREE/tests/link.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm link
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n
  _story_with '- `tests/link.bats`'
  n="$(_line_of 'tests/link.bats')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/link.bats'

  # The QA run takes a symlink that is on disk; it runs (points to zz.bats which fails).
  _story_with '- `tests/link.bats`'
  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'qa: link.bats (-> zz.bats) did not fail\n' >&2; return 1; }
}

@test "a symlink written with the project folder in front names its own line" {
  # An earlier line lists other/tests/link.bats (a normal committed test); the
  # symlink tree/tests/link.bats has the same file name but a different path.
  ln -sf zz.bats "$TREE/tests/link.bats"
  mkdir -p "$TREE/other/tests"
  printf '#!/usr/bin/env bats\n' > "$TREE/other/tests/link.bats"
  printf '%s\n' "@""test \"other\" { true; }" >> "$TREE/other/tests/link.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm link
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local prefix n n_other
  prefix="$(basename "$TREE")"
  _story '- `tests/good.bats`' '- `other/tests/link.bats`' "- \`$prefix/tests/link.bats\`"
  n="$(grep -nF "$prefix/tests/link.bats" "$STORY" | head -1)"
  n="${n%%:*}"
  n_other="$(_line_of 'other/tests/link.bats')" || return 1
  [ "$n" != "$n_other" ] || { printf 'both on the same line\n' >&2; return 1; }

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'link.bats'

  # The QA run takes a symlink that is on disk; it runs (points to zz.bats which fails).
  _story '- `tests/good.bats`' '- `other/tests/link.bats`' "- \`$prefix/tests/link.bats\`"
  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'qa: link.bats (-> zz.bats) did not fail\n' >&2; return 1; }
}

@test "a symlink test of another runner is refused and names the line" {
  _py_runner
  export PATH="$TEST_TMP/py/bin:$PATH"
  [ -z "${BATS_SAVED_PATH:-}" ] || export BATS_SAVED_PATH="$TEST_TMP/py/bin:$BATS_SAVED_PATH"
  _py_file tests/test_link_target.py 'pass test_one'
  ln -sf test_link_target.py "$TREE/tests/test_link.py"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm pylink
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n
  _story '- `tests/good.bats`' '- `tests/test_link.py`'
  n="$(_line_of 'test_link.py')" || return 1
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n'
    printf '    command: "bats tests/ && pytest tests/"\n    timeout_seconds: 60\n'
  } > "$CONFIG"

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'test_link.py'

  _story '- `tests/good.bats`' '- `tests/test_link.py`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'test_link.py'
}

@test "a brace-pattern ending is refused as a pattern and names the line" {
  _py_runner
  export PATH="$TEST_TMP/py/bin:$PATH"
  [ -z "${BATS_SAVED_PATH:-}" ] || export BATS_SAVED_PATH="$TEST_TMP/py/bin:$BATS_SAVED_PATH"
  _py_file tests/test_sum.py 'pass test_one'
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm py
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n
  _story '- `tests/good.bats`' '- `tests/test_sum.{py,pyi}`'
  n="$(_line_of 'test_sum')" || return 1
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n'
    printf '    command: "bats tests/ && pytest tests/"\n    timeout_seconds: 60\n'
  } > "$CONFIG"

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'test_sum' pattern

  _story '- `tests/good.bats`' '- `tests/test_sum.{py,pyi}`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'test_sum' pattern
}

@test "a backslash in the entry is refused and names the line" {
  local n
  _story_with '- `tests/zz\.bats`'
  n="$(_line_of 'zz\')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'zz\'

  _story_with '- `tests/zz\.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'zz\'
}

# Elsewhere in the repository: QA only (merged requires --code-tree at git top).
@test "a bats file elsewhere in the repository names the line, keeps its own advice" {
  local repo="$TEST_TMP/repo"
  mkdir -p "$repo/app/tests" "$repo/lib/tests"
  cp "$TREE/tests/good.bats" "$repo/app/tests/good.bats"
  cp "$TREE/tests/zz.bats" "$repo/lib/tests/other.bats"
  git -C "$repo" init -q
  git -C "$repo" config user.email t@example.com
  git -C "$repo" config user.name t
  git -C "$repo" config commit.gpgsign false
  git -C "$repo" add -A
  git -C "$repo" commit -qm base
  TREE="$repo/app"
  HEAD_X="$(git -C "$repo" rev-parse HEAD)"
  _story '- `tests/good.bats`' '- `lib/tests/other.bats`'
  local n
  n="$(_line_of 'other.bats')" || return 1
  cat > "$CONFIG" <<YAML
project_path: $repo/app
test_execution:
  tier_1:
    placement: local
    command: "bats tests/"
    timeout_seconds: 60
YAML

  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'other.bats' elsewhere
  [[ "$output" == *'keep the entry'* ]] \
    || { printf 'missing "keep the entry" in:\n%s\n' "$output" >&2; return 1; }
  [[ "$output" != *'remove the mention'* ]] \
    || { printf '"remove the mention" found but should be absent in:\n%s\n' "$output" >&2; return 1; }
}

@test "a name with a comma is refused and names the line" {
  local n
  _story_with '- `tests/a,b.bats`'
  n="$(_line_of 'a,b.bats')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'b.bats'

  _story_with '- `tests/a,b.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'b.bats'
}

@test "a name with a quote is refused and names the line" {
  local n
  _story_with "- \`tests/a'b.bats\`"
  n="$(_line_of "a'b.bats")" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'b.bats'

  _story_with "- \`tests/a'b.bats\`"
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'b.bats'
}

# --- Control characters, long multi-byte, and special characters ---

@test "the text of the line is never shown: no secret, no control character, no long line" {
  # A made-up key, ESC, BEL, DEL, U+009B, a right-to-left mark and invalid UTF-8.
  local line
  line="$(printf -- '- \x1b[31m\xc2\x9b\xe2\x80\xae\x80\x80 `tests/nowhere.bats`\x07\x7f: made-up-key-4711 100%% %%s')"
  _story_with "$line"
  local n
  n="$(LC_ALL=C _line_of 'tests/nowhere.bats')" || return 1
  _refused_in_line "$n" 'tests/nowhere.bats' || return 1
  # The listing that the review gate reads and prints, without any cleaning of its own.
  run bash "$RUNNER" --list-bats-files --story-file "$STORY" --config "$CONFIG" --code-tree "$TREE"
  [ "$status" -eq 0 ]
  _says_where "$n" 'tests/nowhere.bats' || return 1
  [ -z "$(printf '%s' "$output" | LC_ALL=C tr -d '\012\040-\176')" ] \
    || { printf 'other than plain characters in the listing\n' >&2; return 1; }
  _qa
  local told="$output"
  _check
  [[ "$told$output" != *4711* ]] || { printf 'the text of the line is shown\n' >&2; return 1; }
  ! grep -rqF 4711 "$OUT" || { printf 'the text of the line is in evidence or report\n' >&2; return 1; }
}

@test "a line of one million bytes gives a short message" {
  { printf '%s\n\n- `tests/nowhere.bats` ' '### File List'; head -c 1000000 /dev/zero | tr '\0' '\200'; echo; } | _story_raw
  _refused_in_line 11 'tests/nowhere.bats' || return 1
  [ "${#output}" -lt 3000 ] || { printf 'the message has %s characters\n' "${#output}" >&2; return 1; }
}

# --- The right line for every spelling ---

@test "an entry with a leading ./ names its line" {
  _story_with '- ./tests/nowhere.bats'
  _refused_in_line 12 './tests/nowhere.bats'
}

@test "an entry with a leading ./ is named, not the same file in the next line" {
  _story '- ./tests/nowhere.bats' '- tests/nowhere.bats'
  _refused_in_line 11 './tests/nowhere.bats'
}

@test "a test that is on disk, not in the commit, and written with ./ names its line" {
  cp "$TREE/tests/good.bats" "$TREE/tests/new.bats"
  _story_with '- `./tests/new.bats`'
  _qa --listed-tests-only
  [ "$status" -eq 3 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where 12 './tests/new.bats'
}

# _commit_all <message>: everything in the tree is in the reviewed commit.
_commit_all() {
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "$1"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
}

# _gone: a test of the commit that the checkout has lost.
_gone() {
  cp "$TREE/tests/zz.bats" "$TREE/tests/gone.bats"
  _commit_then_remove tests/gone.bats
}

@test "a command in backquotes names its line, with ./ and with the project folder" {
  _gone
  local way
  for way in ./tests/gone.bats tree/tests/gone.bats tests//gone.bats; do
    _story "- \`bats $way\`" '- `tests/gone.bats`'
    _qa
    [ "$status" -eq 3 ] || { printf '%s: exit %s\n%s\n' "$way" "$status" "$output" >&2; return 1; }
    _says_where 11 tests/gone.bats gone || { printf 'for %s\n' "$way" >&2; return 1; }
  done
}

@test "a tab between command and path names the line" {
  _story_with "$(printf -- '- `bats\ttests/nowhere.bats`')"
  _refused_in_line 12 'tests/nowhere.bats' || return 1
  _gone
  _story_with "$(printf -- '- `bats\t./tests/gone.bats`')"
  _qa
  [ "$status" -eq 3 ]
  _says_where 12 'tests/gone.bats' gone
}

@test "one file in two spellings: the first line is named" {
  _gone
  _story '- `tree/tests/gone.bats`' '- `tests/gone.bats`'
  _qa
  [ "$status" -eq 3 ]
  _says_where 11 'tests/gone.bats' gone || return 1
  _story '- `tests/gone.bats`' '- `tree/tests/gone.bats`'
  _qa
  _says_where 11 'tests/gone.bats' gone
}

@test "without a project folder in the config, its name in front is another path: the refused line is named" {
  cp "$TREE/tests/good.bats" "$TREE/tests/b.bats"
  _commit_all b
  local folder
  for folder in '' 'project_path: .' 'project_path: ./'; do
    _config
    sed -i.bak "s|^project_path: .*|$folder|" "$CONFIG"
    # The checkout itself lies in a folder "tree".
    _story '- `tests/b.bats`' '- `tree/tests/b.bats`'
    _refused_in_line 12 'tree/tests/b.bats' || { printf 'with "%s"\n' "$folder" >&2; return 1; }
    _qa --listed-tests-only
    [ "$status" -eq 3 ] || { printf 'listed only: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
    _says_where 12 'tree/tests/b.bats' || return 1
  done
}

@test "a bare name that stands for a listed file is not the missing file in another spelling" {
  cp "$TREE/tests/good.bats" "$TREE/tests/only.bats"
  _commit_all only
  local entry
  for entry in ./only.bats lib/../only.bats; do
    _story '- `tests/only.bats`' '- `lib/s.sh` (see only.bats)' "- \`$entry\`"
    _refused_in_line 13 "$entry" || { printf 'for %s\n' "$entry" >&2; return 1; }
    _qa --listed-tests-only
    [ "$status" -eq 3 ] || { printf 'listed only: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
    _says_where 13 "$entry" || return 1
  done
}

@test "a bats pattern as the entry itself is refused and names the line" {
  _story_with '- `tests/z*.bats`'
  _refused_in_line 12 'tests/z*.bats' pattern
}

@test "a missing test of another runner as the entry itself is refused and names the line" {
  local file
  for file in tests/test_nowhere.py tests/nowhere.test.ts calc/nowhere_test.go; do
    _story_with "- \`$file\`"
    _refused_in_line 12 "$file" || { printf 'for %s\n' "$file" >&2; return 1; }
  done
}

@test "a file whose name holds blanks does not stand for its last word" {
  cp "$TREE/tests/good.bats" "$TREE/tests/a b.bats"
  git -C "$TREE" add -A; git -C "$TREE" commit -qm blank
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  _story '- `tests/a b.bats`' '- `b.bats`'
  _refused_in_line 12 'b.bats'
}

@test "a test of the same name in another folder, not in the commit yet, is another file" {
  mkdir "$TREE/tests/sub"
  cp "$TREE/tests/good.bats" "$TREE/tests/sub/nowhere.bats"
  _story '- `tests/sub/nowhere.bats`' '- `tests/nowhere.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where 12 'tests/nowhere.bats'
}

@test "the line is right in a story with CR LF" {
  printf '### File List\r\n\r\n- `tests/good.bats`\r\n- `./tests/nowhere.bats`\r\n' | _story_raw
  _refused_in_line 12 './tests/nowhere.bats'
}

# --- A listed file that the checkout has lost ---

@test "a run of only the listed tests says restore it too when the checkout has lost the file" {
  _gone
  _story_with '- `./tests/gone.bats`'
  _qa --listed-tests-only
  [ "$status" -eq 3 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where 12 'tests/gone.bats is in the reviewed commit but not on disk' gone
}

@test "a relative project path: a file that is not on disk stops the run" {
  _gone
  _story_with '- `tests/gone.bats`'
  sed -i.bak 's/^project_path: .*/project_path: ./' "$CONFIG"
  _here() { ( cd "$TREE" && bash "$RUNNER" --story-key "$KEY" --workdir "$OUT/qa" --config "$CONFIG" --context local \
    --story-file "$STORY" --require-story-scope ); }
  run _here
  [ "$status" -eq 3 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where 12 'tests/gone.bats is in the reviewed commit but not on disk' gone || return 1
  _story_with '- `tests/zz.bats`'
  run _here
  [ "$status" -eq 0 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].pass_count == 1 and .suites[0].fail_count == 1'
}

@test "a pytest or TypeScript test that is not on disk: restore it, the path is right" {
  _py_runner
  export PATH="$TEST_TMP/py/bin:$PATH"
  [ -z "${BATS_SAVED_PATH:-}" ] || export BATS_SAVED_PATH="$TEST_TMP/py/bin:$BATS_SAVED_PATH"
  _py_file tests/test_gone.py 'pass test_one'
  printf 'test("one", () => { expect(Math.max(1, 2)).toBe(2); });\n' > "$TREE/tests/gone.test.ts"
  _commit_then_remove tests/test_gone.py
  rm "$TREE/tests/gone.test.ts"
  local file
  for file in tests/test_gone.py tests/gone.test.ts; do
    _story_with "- \`$file\`"
    _qa
    [ "$status" -eq 3 ] || { printf 'exit %s\n%s\n' "$status" "$output" >&2; return 1; }
    _says_where 12 "$file is in the reviewed commit but not on disk" gone || return 1
  done
}

# --- Guards: behaviour that must stay ---

@test "a bare bats name that is not a file is refused and names the line" {
  local n
  _story '- `tests/good.bats`' '- `missing.bats`'
  n="$(_line_of 'missing.bats')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'missing.bats'

  _story '- `tests/good.bats`' '- `missing.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'missing.bats'
}

@test "a missing test of another runner in a note is a notice, not refused" {
  _py_runner
  export PATH="$TEST_TMP/py/bin:$PATH"
  [ -z "${BATS_SAVED_PATH:-}" ] || export BATS_SAVED_PATH="$TEST_TMP/py/bin:$BATS_SAVED_PATH"
  _py_file tests/test_sum.py 'pass test_one'
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm py
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  _story '- `tests/good.bats`' '- `lib/sum.sh` (see tests/test_missing.py)'
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n'
    printf '    command: "bats tests/ && pytest tests/"\n    timeout_seconds: 60\n'
  } > "$CONFIG"
  _check
  [ "$status" -eq 0 ] || { printf 'merged: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  [[ "$output" == *'passed over'* ]] \
    || { printf 'missing "passed over" in merged output:\n%s\n' "$output" >&2; return 1; }

  _story '- `tests/good.bats`' '- `lib/sum.sh` (see tests/test_missing.py)'
  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].pass_count >= 1' \
    || { printf 'qa: no passed test\n' >&2; return 1; }
}

@test "a bats pattern with * in a note is a notice, not refused" {
  _story '- `tests/good.bats`' '- `lib/sum.sh` (see tests/*.bats)'
  _check
  [ "$status" -eq 0 ] || { printf 'merged: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  [[ "$output" == *'passed over'* ]] \
    || { printf 'missing "passed over" in merged output:\n%s\n' "$output" >&2; return 1; }

  _story '- `tests/good.bats`' '- `lib/sum.sh` (see tests/*.bats)'
  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].pass_count >= 1' \
    || { printf 'qa: no passed test\n' >&2; return 1; }
}

# ---------------------------------------------------------------------------
# Listed .bats file in the commit but missing on disk: the QA run with required
# story scope refuses the run, naming the file and the story line.
# ---------------------------------------------------------------------------

# Helper: commit all staged/untracked files, then remove a file from the working
# tree so it exists only in the commit.  Takes a relative path under $TREE.
# Sets HEAD_X to the commit that holds the file.
_commit_then_remove() {
  local relpath="$1"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "add $(basename "$relpath")"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  rm -f "$TREE/$relpath"
}

@test "a listed bats file in the commit but not on disk refuses the QA run" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/gone.bats"
  printf '%s\n' "@""test \"gone\" { false; }" >> "$TREE/tests/gone.bats"
  _commit_then_remove "tests/gone.bats"
  local n
  _story_with '- `tests/gone.bats`'
  n="$(_line_of 'tests/gone.bats')" || return 1

  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  [[ "$output" == *'in the reviewed commit but not on disk'* ]] \
    || { printf 'missing "in the reviewed commit but not on disk" in:\n%s\n' "$output" >&2; return 1; }
  _says_where "$n" 'tests/gone.bats' gone
  _qa_is '.skipped == true and .suites == []' \
    || { printf 'qa: evidence should be skipped with no suites\n' >&2; return 1; }
}

@test "only the gone file listed, QA run refuses" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/gone.bats"
  printf '%s\n' "@""test \"gone\" { false; }" >> "$TREE/tests/gone.bats"
  _commit_then_remove "tests/gone.bats"
  local n
  _story '- `tests/gone.bats`'
  n="$(_line_of 'tests/gone.bats')" || return 1

  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  [[ "$output" == *'in the reviewed commit but not on disk'* ]] \
    || { printf 'missing "in the reviewed commit but not on disk" in:\n%s\n' "$output" >&2; return 1; }
  _says_where "$n" 'tests/gone.bats' gone
  _qa_is '.skipped == true and .suites == []' \
    || { printf 'qa: evidence should be skipped with no suites\n' >&2; return 1; }
}

@test "a gone file written with the project folder in front refuses the QA run" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/gone.bats"
  printf '%s\n' "@""test \"gone\" { false; }" >> "$TREE/tests/gone.bats"
  _commit_then_remove "tests/gone.bats"
  local prefix n
  prefix="$(basename "$TREE")"
  _story_with "- \`$prefix/tests/gone.bats\`"
  n="$(grep -nF "$prefix/tests/gone.bats" "$STORY" | head -1)"
  n="${n%%:*}"
  [ -n "$n" ] || { printf 'could not find the entry\n' >&2; return 1; }

  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  [[ "$output" == *'in the reviewed commit but not on disk'* ]] \
    || { printf 'missing "in the reviewed commit but not on disk" in:\n%s\n' "$output" >&2; return 1; }
  _says_where "$n" 'gone.bats' gone
  _qa_is '.skipped == true and .suites == []' \
    || { printf 'qa: evidence should be skipped with no suites\n' >&2; return 1; }
}

# Guards: committed deletion is a DELETED notice, the run proceeds, good.bats passes.
@test "a committed deletion is a notice and the run proceeds" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/gone.bats"
  printf '%s\n' "@""test \"gone\" { false; }" >> "$TREE/tests/gone.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "add gone"
  rm -f "$TREE/tests/gone.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "delete gone"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  _story_with '- `tests/gone.bats`'

  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].pass_count == 1' \
    || { printf 'qa: pass_count not 1\n' >&2; return 1; }
  [[ "$output" == *'listed test was deleted'* ]] \
    || { printf 'missing "listed test was deleted" in:\n%s\n' "$output" >&2; return 1; }
  [[ "$output" != *'in the reviewed commit but not on disk'* ]] \
    || { printf 'committed deletion should not say "in the reviewed commit but not on disk":\n%s\n' "$output" >&2; return 1; }
}

# A file on disk but not in the commit still runs (both good.bats and untracked.bats pass).
@test "a file on disk but not in the commit still runs with QA" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/untracked.bats"
  printf '%s\n' "@""test \"untracked\" { true; }" >> "$TREE/tests/untracked.bats"
  _story_with '- `tests/untracked.bats`'

  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].pass_count == 2' \
    || { printf 'qa: pass_count not 2 (good + untracked)\n' >&2; return 1; }
}

# Without --require-story-scope a gone file is silently left out.
@test "without required scope a gone file is silently left out" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/gone.bats"
  printf '%s\n' "@""test \"gone\" { false; }" >> "$TREE/tests/gone.bats"
  _commit_then_remove "tests/gone.bats"
  _story_with '- `tests/gone.bats`'

  run bash "$RUNNER" --story-key "$KEY" --workdir "$OUT/qa" --config "$CONFIG" --context local \
    --story-file "$STORY" --code-tree "$TREE"
  [ "$status" -eq 0 ] || { printf 'qa no scope: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
}

# A symlink on disk whose target exists still runs.
@test "a symlink on disk with a valid target still runs in QA" {
  ln -sf zz.bats "$TREE/tests/link2.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "link2"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  _story_with '- `tests/link2.bats`'

  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s, expected 0\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'qa: link2 (-> zz.bats) did not fail\n' >&2; return 1; }
}

# A committed symlink whose target is missing on disk is refused in QA.
@test "a committed link whose target is missing is refused in QA and names the line" {
  ln -sf nonexistent.bats "$TREE/tests/deadlink.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm "deadlink"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n
  _story_with '- `tests/deadlink.bats`'
  n="$(_line_of 'tests/deadlink.bats')" || return 1

  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/deadlink.bats' gone
}

# A link to a test of another runner written with the project folder in front.
@test "a link to a py test with the project folder in front names its line" {
  _py_runner
  export PATH="$TEST_TMP/py/bin:$PATH"
  [ -z "${BATS_SAVED_PATH:-}" ] || export BATS_SAVED_PATH="$TEST_TMP/py/bin:$BATS_SAVED_PATH"
  _py_file tests/test_link_target2.py 'pass test_one'
  ln -sf test_link_target2.py "$TREE/tests/test_link2.py"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm pylink2
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local prefix n
  prefix="$(basename "$TREE")"
  _story '- `tests/good.bats`' "- \`$prefix/tests/test_link2.py\`"
  n="$(grep -nF "$prefix/tests/test_link2.py" "$STORY" | head -1)"
  n="${n%%:*}"
  [ -n "$n" ] || { printf 'could not find the entry\n' >&2; return 1; }
  { printf 'project_path: tree\ntest_execution:\n  tier_1:\n    placement: local\n'
    printf '    command: "bats tests/ && pytest tests/"\n    timeout_seconds: 60\n'
  } > "$CONFIG"

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'test_link2.py'

  _story '- `tests/good.bats`' "- \`$prefix/tests/test_link2.py\`"
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'test_link2.py'
}

# A SPAN with a wildcard word before the refused name: the line is named.
@test "a SPAN with a wildcard before the refused name names the line" {
  mkdir -p "$TREE/tests"
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/a.bats"
  printf '%s\n' "@""test \"a\" { true; }" >> "$TREE/tests/a.bats"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm span
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  local n
  _story_with '- `bats tests/* tests/nowhere.bats`'
  n="$(_line_of 'tests/nowhere.bats')" || return 1

  _check
  [ "$status" -eq 3 ] || { printf 'merged: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'
  # The wildcard word must not be expanded.
  [[ "$output" != *'tests/a.bats'* ]] \
    || { printf 'wildcard was expanded to tests/a.bats in:\n%s\n' "$output" >&2; return 1; }

  _story_with '- `bats tests/* tests/nowhere.bats`'
  _qa
  [ "$status" -eq 3 ] || { printf 'qa: exit %s, expected 3\n%s\n' "$status" "$output" >&2; return 1; }
  _says_where "$n" 'tests/nowhere.bats'
}

# ---------------------------------------------------------------------------
# A good File List: executed command, counts, not skipped, no new words.
# ---------------------------------------------------------------------------

@test "a good File List runs only the named test, no new words in the output" {
  _story '- `tests/good.bats`'
  _check
  [ "$status" -eq 0 ] || { printf 'merged: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  [[ "$output" == *'good.bats'* ]] || { printf 'good.bats not in output:\n%s\n' "$output" >&2; return 1; }
  local ev
  ev="$(_evidence)"
  [ -f "$ev" ] || { printf 'evidence file missing\n' >&2; return 1; }
  [ "$(jq -r .skipped "$ev")" != "true" ] || { printf 'evidence says skipped\n' >&2; return 1; }
  [[ "$output" != *'write one test per line'* ]] \
    || { printf '"write one test per line" in good-list output\n' >&2; return 1; }
  [[ "$output" != *'line of the story file'* ]] \
    || { printf '"line of the story file" in good-list output\n' >&2; return 1; }

  _ran_anew
  _story '- `tests/good.bats`'
  _qa
  [ "$status" -eq 0 ] || { printf 'qa: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].pass_count == 1' \
    || { printf 'qa: pass_count not 1\n' >&2; return 1; }
  _qa_is '.suites[0].fail_count == 0' \
    || { printf 'qa: fail_count not 0\n' >&2; return 1; }
  local qa_cmd
  qa_cmd="$(jq -r '.suites[0].command // empty' "$(_qa_evidence)")" || true
  [[ "$qa_cmd" == *'good.bats'* ]] || { printf 'qa command does not name good.bats: %s\n' "$qa_cmd" >&2; return 1; }
  [[ "$qa_cmd" != *'zz.bats'* ]] || { printf 'qa command names zz.bats: %s\n' "$qa_cmd" >&2; return 1; }
  [[ "$output" != *'write one test per line'* ]] \
    || { printf '"write one test per line" in good-list qa output\n' >&2; return 1; }
}

# ---------------------------------------------------------------------------
# Hostile cases: each runs both modes (merged exit 2, QA fail_count 1).
# ---------------------------------------------------------------------------

@test "hostile: CRLF line ending" {
  printf '### File List\r\n\r\n- `tests/good.bats`\r\n- `tests/zz.bats`\r\n' | _story_raw
  _check
  [ "$status" -eq 2 ] || { printf 'crlf merged: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _ran_anew
  _qa
  [ "$status" -eq 0 ] || { printf 'crlf qa: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'crlf qa: fail_count not 1\n' >&2; return 1; }
}

@test "hostile: tab after dash" {
  _run_form "$(printf -- '-\t\`tests/zz.bats\`')"
}

@test "hostile: same test name on two lines" {
  _story '- `tests/zz.bats`' '- `tests/zz.bats`: run, not changed'
  _check
  [ "$status" -eq 2 ] || { printf 'dup merged: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _ran_anew
  _qa
  [ "$status" -eq 0 ] || { printf 'dup qa: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'dup qa: fail_count not 1\n' >&2; return 1; }
}

@test "hostile: a name that is part of a longer name on an earlier line" {
  printf '#!/usr/bin/env bats\n' > "$TREE/tests/zz.bats.orig"
  printf '%s\n' "@""test \"orig\" { true; }" >> "$TREE/tests/zz.bats.orig"
  git -C "$TREE" add -A
  git -C "$TREE" commit -qm orig
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  _story '- `tests/zz.bats.orig`' '- `tests/zz.bats`'
  _check
  [ "$status" -eq 2 ] || { printf 'substr merged: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _ran_anew
  _qa
  [ "$status" -eq 0 ] || { printf 'substr qa: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'substr qa: fail_count not 1\n' >&2; return 1; }
}

@test "hostile: two File List headings both contribute" {
  {
    printf '%s\n' '### File List' '' '- `tests/good.bats`' '' '## Notes' '' 'some text' '' '### File List' '' '- `tests/zz.bats`'
  } | _story_raw
  _check
  [ "$status" -eq 2 ] || { printf 'two-headings merged: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _ran_anew
  _qa
  [ "$status" -eq 0 ] || { printf 'two-headings qa: exit %s\n%s\n' "$status" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'two-headings qa: fail_count not 1\n' >&2; return 1; }
}

@test "hostile: very long line" {
  local long
  long="- \`tests/zz.bats\`: $(head -c 2000 /dev/zero | tr '\0' 'x')"
  _run_form "$long"
}

@test "hostile: pipe and percent in the line" {
  _run_form '- `tests/zz.bats` | notes 100%'
}

@test "hostile: a line inside a code fence does not end the section" {
  {
    printf '%s\n' '### File List' '' '- `tests/good.bats`' '' '```' '### Not a heading' '- `tests/zz.bats`' '```'
  } | _story_raw
  _check
  local merged_exit="$status"
  _ran_anew
  _qa
  local qa_exit="$status"
  printf 'fence: merged exit %s, qa exit %s\n' "$merged_exit" "$qa_exit" >&2
  [ "$merged_exit" -eq 2 ] || { printf 'fence merged: exit %s\n%s\n' "$merged_exit" "$output" >&2; return 1; }
  [ "$qa_exit" -eq 0 ] || { printf 'fence qa: exit %s\n%s\n' "$qa_exit" "$output" >&2; return 1; }
  _qa_is '.suites[0].fail_count == 1' \
    || { printf 'fence qa: fail_count not 1\n' >&2; return 1; }
}

@test "hostile: nested list indentation" {
  _run_form '  - `tests/zz.bats`'
}

# ---------------------------------------------------------------------------
# Skill pages and doc pages show the example line and the stop sentence.
# ---------------------------------------------------------------------------

@test "pages show the example line and the stop sentence" {
  local root
  root="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  local ta_skill="$root/skills/gaia-test-automate/SKILL.md"
  local qa_skill="$root/skills/gaia-qa-tests/SKILL.md"
  local ta_html
  ta_html="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/documentation/commands/gaia-test-automate.html"
  local qa_html
  qa_html="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)/documentation/commands/gaia-review-qa.html"

  local stop_sentence="A line that cannot be read as a test file stops the run before anything runs, and the message names the entry, the line of the story file and the form to write."

  local page
  for page in "$ta_skill" "$qa_skill" "$ta_html" "$qa_html"; do
    [ -f "$page" ] || { printf 'missing: %s\n' "$page" >&2; return 1; }
    grep -qF 'tests/add.bats' "$page" || { printf 'no example line in %s\n' "$page" >&2; return 1; }
  done

  for page in "$ta_skill" "$qa_skill" "$ta_html" "$qa_html"; do
    grep -qF "$stop_sentence" "$page" || { printf 'no stop sentence in %s\n' "$page" >&2; return 1; }
  done

  for page in "$ta_skill" "$ta_html"; do
    ! grep -qF 'Without the backquotes the line is not recognised as a test' "$page" \
      || { printf 'false sentence still in %s\n' "$page" >&2; return 1; }
  done
}
