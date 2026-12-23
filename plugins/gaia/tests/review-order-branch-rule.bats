#!/usr/bin/env bats
# review-order-branch-rule.bats — one shared rule decides whether a branch
# belongs to a story. find-worktree, check-worktree and every review gate-write
# block use it: a fix/ (or other story-type) branch with the key in any letter
# case is accepted; a branch of another story or a branch naming no story is
# refused and no gate row is written; a feat/ worktree behaves as before.

load 'test_helper.bash'

setup_file() {
  _litter_snapshot_before
  printf '%s\n' "$BASH_VERSION" >&3
}

setup() {
  common_setup
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH CHECKPOINT_ROOT GAIA_SHARED_CONFIG
  PLUGIN_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPTS="$PLUGIN_ROOT/skills/gaia-dev-story/scripts"
  RO="$SCRIPTS/review-order.sh"
  mkdir -p "$TEST_TMP/home" "$TEST_TMP/tmp"
  export HOME="$TEST_TMP/home" TMPDIR="$TEST_TMP/tmp"
  export GIT_CONFIG_NOSYSTEM=1
  KEY="E900-S1" # lint-pack:allow leaked-identifiers — synthetic fixture story key
  LK="$(printf '%s' "$KEY" | tr 'A-Z' 'a-z')"
  GATE_SKILLS="gaia-code-review gaia-qa-tests gaia-review-security gaia-test-review gaia-review-perf gaia-performance-review gaia-security-review gaia-run-all-reviews"
}

teardown() { common_teardown; }

# A missing script under test is a failure, never a skip.
_require_ro() {
  [ -x "$RO" ] || { echo "script under test is missing: $RO"; return 1; }
}

# _fixture <root> — a project root holding .gaia/config, the story file and a
# code repository at <root>/code with one commit on staging.
_fixture() {
  local root="$1"
  mkdir -p "$root/.gaia/config" "$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug"
  printf 'project:\n  name: fixture\n' > "$root/.gaia/config/project-config.yaml"
  cat > "$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug/story.md" <<STORY
---
key: "${KEY}"
status: review
---
## Review Gate

| Review | Status | Report | Reviewed SHA |
|--------|--------|--------|--------------|
| Code Review | UNVERIFIED | — | absent |
STORY
  git init -q -b staging "$root/code"
  git -C "$root/code" -c user.email=t@t.local -c user.name=t commit -q --allow-empty -m init
}

# _add_wt <root> <name> <branch> — a linked worktree with one commit of its own.
_add_wt() {
  local root="$1" name="$2" branch="$3"
  git -C "$root/code" worktree add -q -b "$branch" "$root/.gaia-worktrees/$name" >/dev/null 2>&1
  git -C "$root/.gaia-worktrees/$name" -c user.email=t@t.local -c user.name=t commit -q --allow-empty -m "work on $branch"
}

# _block <skill> <n> — the n-th published gate-write block of a review skill.
_block() {
  awk -v want="$2" '
    /^[[:space:]]*```bash$/ { in_b = 1; buf = ""; next }
    /^[[:space:]]*```$/ {
      if (in_b && buf ~ /_wt_arg="\{worktree\}"/) { n++; if (n == want) { printf "%s", buf; exit } }
      in_b = 0; next
    }
    in_b { buf = buf $0 "\n" }
  ' "$PLUGIN_ROOT/skills/$1/SKILL.md"
}

# _run_block <skill> <n> <root> <worktree> <merged_commit> — run one block with
# its placeholders filled; review-gate.sh is replaced by a stub that appends
# its arguments to <root>/gate-calls.
_run_block() {
  local skill="$1" n="$2" root="$3" wt="$4" mc="$5" code script
  code="$(_block "$skill" "$n")"
  [ -n "$code" ] || { echo "no gate-write block $n in $skill"; return 1; }
  mkdir -p "$root/stub"
  cat > "$root/stub/review-gate.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$root/gate-calls"
STUB
  chmod +x "$root/stub/review-gate.sh"
  script="$root/gate-$skill-$n.sh"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'cd "%s"\n' "$root"
    printf 'export PROJECT_ROOT="%s" PROJECT_PATH="%s"\n' "$root" "$root/code"
    printf 'REPORT_PATH="%s/report.md"\n' "$root"
    printf 'EXECUTION_EVIDENCE_PATH="%s/evidence.json"\n' "$root"
    printf '%s\n' "$code" \
      | sed -e "s|{story_key}|$KEY|g" -e "s|{worktree}|$wt|g" -e "s|{merged_commit}|$mc|g" \
            -e 's/{PASSED|FAILED}/PASSED/g' -e 's/{verdict}/PASSED/g' -e 's/{gate_name}/Code Review/g' \
            -e "s|<absolute-path-to-per-review-report>|$root/report.md|g" -e 's/\[--execution-evidence.*\]//g' \
            -e 's/{report_path}/report.md/g' -e 's/{[a-z_]*epoch_ms}/1/g' -e 's/{token_estimate[a-z_]*}/1/g' \
            -e 's/{round_ordinal}/1/g' -e 's/{run_id}/r1/g' \
            -e "s|\${CLAUDE_PLUGIN_ROOT}/scripts/review-gate\.sh|$root/stub/review-gate.sh|g" \
            -e "s|bash scripts/review-gate\.sh|bash $root/stub/review-gate.sh|g"
  } > "$script"
  CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" run bash "$script"
}

# _all_blocks — "<skill> <n>" for every gate-write block of every review skill.
_all_blocks() {
  local s n
  for s in $GATE_SKILLS; do
    n=1
    while [ -n "$(_block "$s" "$n")" ]; do
      printf '%s %s\n' "$s" "$n"
      n=$((n + 1))
    done
  done
}

# ---------------------------------------------------------------------------
# The rule itself
# ---------------------------------------------------------------------------

@test "branch rule: story branch types with the key in any letter case are accepted" {
  _require_ro
  local b
  for b in "fix/$LK-resolver" "fix/$KEY-resolver" "feat/$KEY-slug" "feat/$LK-slug" \
           "feature/$KEY-x" "hotfix/$LK-x" "bugfix/$LK-x" "fix/$LK"; do
    run "$RO" branch-matches --story-key "$KEY" --branch "$b"
    [ "$status" -eq 0 ] || { echo "refused $b: $output"; return 1; }
  done
}

@test "branch rule: a longer or shorter key, no key or another branch type is refused" {
  _require_ro
  local b
  for b in "fix/${LK}0-x" "feat/${KEY}0-x" "feat/${KEY}000" "fix/${LK%1}-x" "fix/no-key-here" \
           "feat/${LK}x" "chore/$LK-x" "$LK-x" "staging" "fix/" "feat/x$KEY-y"; do
    run "$RO" branch-matches --story-key "$KEY" --branch "$b"
    [ "$status" -eq 1 ] || { echo "accepted $b (status $status)"; return 1; }
    [[ "$output" == *"$b"* ]] && [[ "$output" == *"$KEY"* ]] || { echo "message does not name branch and key: $output"; return 1; }
  done
}

@test "branch rule: an empty branch is refused and a bad key is a usage error" {
  _require_ro
  run "$RO" branch-matches --story-key "$KEY" --branch ""
  [ "$status" -eq 1 ]
  run "$RO" branch-matches --story-key 'E9*' --branch "fix/e9-x"
  [ "$status" -eq 1 ]
  run "$RO" branch-matches --branch "fix/$LK-x"
  [ "$status" -eq 2 ]
}

# ---------------------------------------------------------------------------
# find-worktree
# ---------------------------------------------------------------------------

@test "find-worktree finds a fix/ worktree with the key in lowercase" {
  _require_ro
  local root="$TEST_TMP/fw-fix"
  _fixture "$root"
  _add_wt "$root" "$KEY" "fix/$LK-resolver-authority"
  PROJECT_PATH="$root/code" PROJECT_ROOT="$root" run "$RO" find-worktree --story-key "$KEY"
  [ "$status" -eq 0 ]
  [ "$output" = "$root/.gaia-worktrees/$KEY" ]
}

@test "find-worktree finds a feat/ worktree as before" {
  _require_ro
  local root="$TEST_TMP/fw-feat"
  _fixture "$root"
  _add_wt "$root" "$KEY" "feat/${KEY}-fixture"
  PROJECT_PATH="$root/code" PROJECT_ROOT="$root" run "$RO" find-worktree --story-key "$KEY"
  [ "$status" -eq 0 ]
  [ "$output" = "$root/.gaia-worktrees/$KEY" ]
}

@test "find-worktree skips worktrees of other stories and branches naming no story" {
  _require_ro
  local root="$TEST_TMP/fw-other"
  _fixture "$root"
  _add_wt "$root" a "fix/${LK}0-x"
  _add_wt "$root" b "feat/${KEY}0-x"
  _add_wt "$root" c "fix/${LK%1}-x"
  _add_wt "$root" d "fix/no-key-here"
  PROJECT_PATH="$root/code" PROJECT_ROOT="$root" run "$RO" find-worktree --story-key "$KEY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no worktree on a branch of story $KEY"* ]]
}

# ---------------------------------------------------------------------------
# Gate-write blocks
# ---------------------------------------------------------------------------

@test "inventory: nine gate-write blocks, none keeps its own feat/ branch pattern" {
  local s count=0 blocks
  blocks="$(_all_blocks)"
  count="$(printf '%s\n' "$blocks" | grep -c .)"
  [ "$count" -eq 9 ] || { echo "expected 9 gate-write blocks, found $count:"; printf '%s\n' "$blocks"; return 1; }
  for s in $GATE_SKILLS; do
    if grep -n 'feat/{story_key}-\*)' "$PLUGIN_ROOT/skills/$s/SKILL.md"; then
      echo "$s keeps its own feat/{story_key}-* case pattern"; return 1
    fi
  done
  if grep -n 'feat/"\${_story_key}"-\*' "$PLUGIN_ROOT/skills/gaia-code-review/scripts/setup.sh"; then
    echo "code-review setup.sh keeps its own feat/ pattern"; return 1
  fi
}

@test "inventory: every gate-write block checks both worktree paths with the shared rule" {
  local s n line code checks
  while read -r s n; do
    code="$(_block "$s" "$n")"
    checks="$(grep -c 'check-worktree --story-key "{story_key}"' <<< "$code")"
    [ "$checks" -eq 2 ] || { echo "$s block $n has $checks check-worktree calls, expected 2"; return 1; }
    grep -q 'commit-checkout --story-key "{story_key}" --commit "\$_commit_arg")"' <<< "$code" \
      || { echo "$s block $n has no merged-commit checkout"; return 1; }
    grep -q 'commit-checkout --story-key "{story_key}" --commit "\$_commit_arg" --remove' <<< "$code" \
      || { echo "$s block $n does not remove the merged-commit checkout"; return 1; }
  done <<< "$(_all_blocks)"
}

@test "every gate-write block records a fix/ worktree passed with --worktree" {
  _require_ro
  local root="$TEST_TMP/gb-fix" s n head
  _fixture "$root"
  _add_wt "$root" "$KEY" "fix/$LK-fixture"
  head="$(git -C "$root/.gaia-worktrees/$KEY" rev-parse HEAD)"
  while read -r s n; do
    rm -f "$root/gate-calls"
    _run_block "$s" "$n" "$root" "$root/.gaia-worktrees/$KEY" ""
    [ "$status" -eq 0 ] || { echo "$s block $n: $output"; return 1; }
    grep -q -- "--sha $head --repo $root/.gaia-worktrees/$KEY" "$root/gate-calls" \
      || { echo "$s block $n did not bind the row to the worktree HEAD"; cat "$root/gate-calls"; return 1; }
  done <<< "$(_all_blocks)"
}

@test "every gate-write block finds and records a fix/ worktree without --worktree" {
  _require_ro
  local root="$TEST_TMP/gb-fix-find" s n head
  _fixture "$root"
  _add_wt "$root" "$KEY" "fix/$KEY-upper"
  head="$(git -C "$root/.gaia-worktrees/$KEY" rev-parse HEAD)"
  while read -r s n; do
    rm -f "$root/gate-calls"
    _run_block "$s" "$n" "$root" "" ""
    [ "$status" -eq 0 ] || { echo "$s block $n: $output"; return 1; }
    grep -q -- "--sha $head" "$root/gate-calls" || { echo "$s block $n: wrong or no row"; return 1; }
  done <<< "$(_all_blocks)"
}

@test "every gate-write block refuses a branch of another story or of no story, writing no row" {
  _require_ro
  local root="$TEST_TMP/gb-wrong" s n wt before
  _fixture "$root"
  _add_wt "$root" a "fix/${LK}0-x"
  _add_wt "$root" b "feat/${KEY}0-x"
  _add_wt "$root" c "fix/${LK%1}-x"
  _add_wt "$root" d "fix/no-key-here"
  before="$(cat "$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug/story.md")"
  while read -r s n; do
    for wt in a b c d; do
      rm -f "$root/gate-calls"
      _run_block "$s" "$n" "$root" "$root/.gaia-worktrees/$wt" ""
      [ "$status" -ne 0 ] || { echo "$s block $n accepted worktree $wt"; return 1; }
      [[ "$output" == *"is not a branch of story $KEY"* ]] || { echo "$s block $n: $output"; return 1; }
      [ ! -e "$root/gate-calls" ] || { echo "$s block $n wrote a row for $wt"; return 1; }
    done
    rm -f "$root/gate-calls"
    _run_block "$s" "$n" "$root" "" ""
    [ "$status" -ne 0 ] && [ ! -e "$root/gate-calls" ] || { echo "$s block $n found a worktree of another story"; return 1; }
  done <<< "$(_all_blocks)"
  [ "$before" = "$(cat "$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug/story.md")" ]
}

@test "every gate-write block still records a feat/ worktree as before" {
  _require_ro
  local root="$TEST_TMP/gb-feat" s n head
  _fixture "$root"
  _add_wt "$root" "$KEY" "feat/${KEY}-fixture"
  head="$(git -C "$root/.gaia-worktrees/$KEY" rev-parse HEAD)"
  while read -r s n; do
    rm -f "$root/gate-calls"
    _run_block "$s" "$n" "$root" "$root/.gaia-worktrees/$KEY" ""
    [ "$status" -eq 0 ] || { echo "$s block $n: $output"; return 1; }
    grep -q -- "--sha $head" "$root/gate-calls" || { echo "$s block $n: wrong or no row"; return 1; }
  done <<< "$(_all_blocks)"
}

@test "a fix/ worktree PASSED still needs the report: the real gate writer refuses without one" {
  _require_ro
  local root="$TEST_TMP/gb-live" code script story
  _fixture "$root"
  _add_wt "$root" "$KEY" "fix/$LK-fixture"
  story="$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug/story.md"
  code="$(_block gaia-code-review 1)"
  script="$root/live.sh"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\ncd "%s"\n' "$root"
    printf 'REPORT_PATH="%s/no-such-report.md"\n' "$root"
    printf '%s\n' "$code" | sed -e "s|{story_key}|$KEY|g" -e "s|{worktree}|$root/.gaia-worktrees/$KEY|g" \
      -e "s|{merged_commit}||g" -e 's/{PASSED|FAILED}/PASSED/g'
  } > "$script"
  cp "$story" "$root/story.before"
  CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" run bash "$script"
  [ "$status" -ne 0 ]
  cmp -s "$story" "$root/story.before"
}

@test "code-review setup accepts a fix/ worktree and refuses another story's worktree" {
  _require_ro
  local root="$TEST_TMP/setup" setup_sh="$PLUGIN_ROOT/skills/gaia-code-review/scripts/setup.sh"
  [ -x "$setup_sh" ] || { echo "script under test is missing: $setup_sh"; return 1; }
  _fixture "$root"
  mkdir -p "$root/skill/config" "$root/_memory/checkpoints"
  cat > "$root/skill/config/project-config.yaml" <<YAML
project_root: ${root}
project_path: ${root}
memory_path: ${root}/_memory
checkpoint_path: ${root}/_memory/checkpoints
installed_path: ${root}/_gaia
framework_version: 1.227.0
date: 2026-11-17
test_artifacts: ${root}/.gaia/artifacts/test-artifacts
planning_artifacts: ${root}/.gaia/artifacts/planning-artifacts
implementation_artifacts: ${root}/.gaia/artifacts/implementation-artifacts
YAML
  cp "$root/skill/config/project-config.yaml" "$root/.gaia/config/project-config.yaml"
  _add_wt "$root" "$KEY" "fix/$LK-fixture"
  _add_wt "$root" other "fix/${LK}0-other"
  run env CLAUDE_SKILL_DIR="$root/skill" PROJECT_PATH="$root" PROJECT_ROOT="$root" \
    ARGUMENTS="$KEY --run-id r --worktree $root/.gaia-worktrees/$KEY" bash "$setup_sh"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [[ "$output" == *"worktree validated"* ]]
  run env CLAUDE_SKILL_DIR="$root/skill" PROJECT_PATH="$root" PROJECT_ROOT="$root" \
    ARGUMENTS="$KEY --run-id r --worktree $root/.gaia-worktrees/other" bash "$setup_sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not a branch of story $KEY"* ]]
}

teardown_file() {
  _litter_check_after
}
