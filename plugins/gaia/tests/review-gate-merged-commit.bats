#!/usr/bin/env bats
# review-gate-merged-commit.bats — a merged story with no worktree is reviewed
# from an unchanged, detached checkout of one commit on the integration branch.
# The gate row is bound to that commit, no feat/ worktree is made, the checkout
# is removed afterwards, and a commit off the integration branch is refused.

load 'test_helper.bash'

setup_file() {
  _litter_snapshot_before
  printf '%s\n' "$BASH_VERSION" >&3
}

setup() {
  common_setup
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH CHECKPOINT_ROOT GAIA_SHARED_CONFIG PROJECT_CONFIG
  PLUGIN_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"
  SCRIPTS="$PLUGIN_ROOT/skills/gaia-dev-story/scripts"
  RO="$SCRIPTS/review-order.sh"
  mkdir -p "$TEST_TMP/home" "$TEST_TMP/tmp"
  export HOME="$TEST_TMP/home" TMPDIR="$TEST_TMP/tmp"
  export GIT_CONFIG_NOSYSTEM=1
  KEY="E900-S2" # lint-pack:allow leaked-identifiers — synthetic fixture story key
  GATE_SKILLS="gaia-code-review gaia-qa-tests gaia-review-security gaia-test-review gaia-review-perf gaia-performance-review gaia-security-review gaia-run-all-reviews"
  ROOT="$TEST_TMP/proj"
  _fixture "$ROOT"
  export PROJECT_ROOT="$ROOT" PROJECT_PATH="$ROOT/code"
}

teardown() { common_teardown; }

_require_ro() {
  [ -x "$RO" ] || { echo "script under test is missing: $RO"; return 1; }
}

_git() { git -C "$ROOT/code" -c user.email=t@t.local -c user.name=t "$@"; }

# _fixture <root> — project root with a promotion chain on staging, the story
# file, and a code repository where M is merged on staging and X exists only on
# a side branch.
_fixture() {
  local root="$1"
  mkdir -p "$root/.gaia/config" "$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug"
  cat > "$root/.gaia/config/project-config.yaml" <<'YAML'
project:
  name: fixture
ci_cd:
  promotion_chain:
    - id: staging
      name: Staging
      branch: staging
YAML
  cat > "$root/.gaia/artifacts/implementation-artifacts/epic-E900-fixture/${KEY}-slug/story.md" <<STORY
---
key: "${KEY}"
status: review
---
STORY
  git init -q -b staging "$root/code"
  git -C "$root/code" -c user.email=t@t.local -c user.name=t commit -q --allow-empty -m init
  git -C "$root/code" checkout -q -b "fix/merged-story"
  printf 'fixed\n' > "$root/code/fixed.txt"
  git -C "$root/code" add fixed.txt
  git -C "$root/code" -c user.email=t@t.local -c user.name=t commit -q -m "fix the thing"
  git -C "$root/code" checkout -q staging
  git -C "$root/code" -c user.email=t@t.local -c user.name=t merge -q --no-ff -m "merge fix" "fix/merged-story"
  git -C "$root/code" branch -q -D "fix/merged-story"
  M="$(git -C "$root/code" rev-parse HEAD)"
  git -C "$root/code" checkout -q -b side
  git -C "$root/code" -c user.email=t@t.local -c user.name=t commit -q --allow-empty -m "side only"
  X="$(git -C "$root/code" rev-parse HEAD)"
  git -C "$root/code" checkout -q staging
}

_checkout_path() { printf '%s/.gaia-worktrees/%s-commit-%s' "$ROOT" "$KEY" "$(printf '%s' "$1" | cut -c1-12)"; }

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

# _run_block <skill> <n> <worktree> <merged_commit> [<pre-command>]
_run_block() {
  local skill="$1" n="$2" wt="$3" mc="$4" pre="${5:-}" code script
  code="$(_block "$skill" "$n")"
  [ -n "$code" ] || { echo "no gate-write block $n in $skill"; return 1; }
  mkdir -p "$ROOT/stub"
  cat > "$ROOT/stub/review-gate.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ROOT/gate-calls"
STUB
  chmod +x "$ROOT/stub/review-gate.sh"
  script="$TEST_TMP/gate-$skill-$n.sh"
  {
    printf '#!/usr/bin/env bash\nset -euo pipefail\n'
    printf 'cd "%s"\n' "$ROOT"
    printf 'export PROJECT_ROOT="%s" PROJECT_PATH="%s"\n' "$ROOT" "$ROOT/code"
    printf 'REPORT_PATH="%s/report.md"\nEXECUTION_EVIDENCE_PATH="%s/evidence.json"\n' "$ROOT" "$ROOT"
    printf '%s\n' "$pre"
    printf '%s\n' "$code" \
      | sed -e "s|{story_key}|$KEY|g" -e "s|{worktree}|$wt|g" -e "s|{merged_commit}|$mc|g" \
            -e 's/{PASSED|FAILED}/PASSED/g' -e 's/{verdict}/PASSED/g' -e 's/{gate_name}/Code Review/g' \
            -e "s|<absolute-path-to-per-review-report>|$ROOT/report.md|g" -e 's/\[--execution-evidence.*\]//g' \
            -e 's/{report_path}/report.md/g' -e 's/{[a-z_]*epoch_ms}/1/g' -e 's/{token_estimate[a-z_]*}/1/g' \
            -e 's/{round_ordinal}/1/g' -e 's/{run_id}/r1/g' \
            -e "s|\${CLAUDE_PLUGIN_ROOT}/scripts/review-gate\.sh|$ROOT/stub/review-gate.sh|g" \
            -e "s|bash scripts/review-gate\.sh|bash $ROOT/stub/review-gate.sh|g"
  } > "$script"
  CLAUDE_PLUGIN_ROOT="$PLUGIN_ROOT" run bash "$script"
}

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

# No worktree is left behind and no feat/ branch was made.
_assert_no_leftovers() {
  [ ! -e "$(_checkout_path "$M")" ] || { echo "checkout left behind"; return 1; }
  [ "$(git -C "$ROOT/code" worktree list --porcelain | grep -c '^worktree ')" -eq 1 ] \
    || { echo "a worktree is still registered:"; git -C "$ROOT/code" worktree list; return 1; }
  [ -z "$(git -C "$ROOT/code" branch --list 'feat/*')" ] || { echo "a feat/ branch was made"; return 1; }
}

# ---------------------------------------------------------------------------
# commit-checkout
# ---------------------------------------------------------------------------

@test "commit-checkout makes a detached checkout of a merged commit and removes it" {
  _require_ro
  run "$RO" commit-checkout --story-key "$KEY" --commit "$(printf '%s' "$M" | cut -c1-10)"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  [ "$output" = "$(_checkout_path "$M")" ]
  [ "$(git -C "$output" rev-parse HEAD)" = "$M" ]
  run git -C "$(_checkout_path "$M")" symbolic-ref -q HEAD
  [ "$status" -ne 0 ]
  [ -f "$(_checkout_path "$M")/fixed.txt" ]
  # A second call reuses the same unchanged checkout.
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M"
  [ "$status" -eq 0 ] && [ "$output" = "$(_checkout_path "$M")" ]
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M" --remove
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  _assert_no_leftovers
}

@test "commit-checkout refuses a commit that is not on the integration branch" {
  _require_ro
  run "$RO" commit-checkout --story-key "$KEY" --commit "$X"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$X"* ]] && [[ "$output" == *"integration branch staging"* ]]
  [ ! -e "$(_checkout_path "$X")" ]
}

@test "commit-checkout refuses an unknown or malformed commit" {
  _require_ro
  local c
  for c in "0123456789abcdef0123" "HEAD" "--remove" "abc" "$M$M" "deadbeef;rm"; do
    run "$RO" commit-checkout --story-key "$KEY" --commit "$c"
    [ "$status" -ne 0 ] || { echo "accepted commit '$c'"; return 1; }
  done
  [ ! -d "$ROOT/.gaia-worktrees" ] || [ -z "$(ls -A "$ROOT/.gaia-worktrees")" ]
}

@test "commit-checkout refuses when no integration branch is configured" {
  _require_ro
  printf 'project:\n  name: fixture\n' > "$ROOT/.gaia/config/project-config.yaml"
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M"
  [ "$status" -eq 1 ]
  [[ "$output" == *"integration branch"* ]]
  [ ! -e "$(_checkout_path "$M")" ]
}

@test "a changed checkout is refused and kept, never removed by force" {
  _require_ro
  local p
  p="$("$RO" commit-checkout --story-key "$KEY" --commit "$M")"
  printf 'changed\n' >> "$p/fixed.txt"
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M"
  [ "$status" -eq 1 ] && [[ "$output" == *"fixed.txt"* ]]
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M" --remove
  [ "$status" -eq 1 ]
  [ -d "$p" ]
  git -C "$p" checkout -q -- fixed.txt
  printf 'new\n' > "$p/new-file.txt"
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M" --remove
  [ "$status" -eq 1 ] && [ -f "$p/new-file.txt" ]
  rm -f "$p/new-file.txt"
  run "$RO" commit-checkout --story-key "$KEY" --commit "$M" --remove
  [ "$status" -eq 0 ]
  _assert_no_leftovers
}

# ---------------------------------------------------------------------------
# check-worktree on detached checkouts
# ---------------------------------------------------------------------------

@test "check-worktree accepts only the story's own unchanged commit checkout" {
  _require_ro
  local p
  p="$("$RO" commit-checkout --story-key "$KEY" --commit "$M")"
  run "$RO" check-worktree --story-key "$KEY" --path "$p"
  [ "$status" -eq 0 ] || { echo "$output"; return 1; }
  # Another story's key does not own it.
  run "$RO" check-worktree --story-key "${KEY}0" --path "$p"
  [ "$status" -eq 1 ]
  # A detached checkout elsewhere is not accepted.
  git -C "$ROOT/code" worktree add -q --detach "$ROOT/elsewhere" "$M" >/dev/null 2>&1
  run "$RO" check-worktree --story-key "$KEY" --path "$ROOT/elsewhere"
  [ "$status" -eq 1 ] && [[ "$output" == *"detached"* ]]
  # A detached checkout named like the story's but holding an off-branch commit.
  git -C "$ROOT/code" worktree add -q --detach "$(_checkout_path "$X")" "$X" >/dev/null 2>&1
  run "$RO" check-worktree --story-key "$KEY" --path "$(_checkout_path "$X")"
  [ "$status" -eq 1 ] && [[ "$output" == *"not on the integration branch"* ]]
}

# ---------------------------------------------------------------------------
# Gate-write blocks
# ---------------------------------------------------------------------------

@test "every gate-write block binds the row of a merged story to the given commit" {
  _require_ro
  local s n short
  short="$(printf '%s' "$M" | cut -c1-9)"
  while read -r s n; do
    rm -f "$ROOT/gate-calls"
    _run_block "$s" "$n" "" "$short"
    [ "$status" -eq 0 ] || { echo "$s block $n: $output"; return 1; }
    grep -q -- "--sha $M --repo $(_checkout_path "$M")" "$ROOT/gate-calls" \
      || { echo "$s block $n: row not bound to the merged commit"; cat "$ROOT/gate-calls"; return 1; }
    _assert_no_leftovers || { echo "$s block $n"; return 1; }
  done <<< "$(_all_blocks)"
}

@test "every gate-write block accepts the merged-commit checkout passed as --worktree" {
  _require_ro
  local s n p
  p="$("$RO" commit-checkout --story-key "$KEY" --commit "$M")"
  while read -r s n; do
    rm -f "$ROOT/gate-calls"
    _run_block "$s" "$n" "$p" ""
    [ "$status" -eq 0 ] || { echo "$s block $n: $output"; return 1; }
    grep -q -- "--sha $M" "$ROOT/gate-calls" || { echo "$s block $n: no row"; return 1; }
  done <<< "$(_all_blocks)"
}

@test "every gate-write block refuses a commit off the integration branch and writes no row" {
  _require_ro
  local s n
  while read -r s n; do
    rm -f "$ROOT/gate-calls"
    _run_block "$s" "$n" "" "$X"
    [ "$status" -ne 0 ] || { echo "$s block $n accepted an off-branch commit"; return 1; }
    [[ "$output" == *"not on the integration branch"* ]] || { echo "$s block $n: $output"; return 1; }
    [ ! -e "$ROOT/gate-calls" ] || { echo "$s block $n wrote a row"; return 1; }
  done <<< "$(_all_blocks)"
  [ ! -e "$(_checkout_path "$X")" ]
}

@test "a review that changed the checkout records nothing and keeps the checkout" {
  _require_ro
  local p
  p="$("$RO" commit-checkout --story-key "$KEY" --commit "$M")"
  printf 'changed by the review\n' > "$p/fixed.txt"
  rm -f "$ROOT/gate-calls"
  _run_block gaia-code-review 1 "" "$M"
  [ "$status" -ne 0 ]
  [ ! -e "$ROOT/gate-calls" ]
  [ -d "$p" ]
  git -C "$p" checkout -q -- fixed.txt
  "$RO" commit-checkout --story-key "$KEY" --commit "$M" --remove
}

@test "a gate-write block refuses --worktree and --commit together" {
  _require_ro
  local p
  p="$("$RO" commit-checkout --story-key "$KEY" --commit "$M")"
  rm -f "$ROOT/gate-calls"
  _run_block gaia-code-review 1 "$p" "$M"
  [ "$status" -ne 0 ] && [[ "$output" == *"not both"* ]]
  [ ! -e "$ROOT/gate-calls" ]
  "$RO" commit-checkout --story-key "$KEY" --commit "$M" --remove
}

teardown_file() {
  _litter_check_after
}
