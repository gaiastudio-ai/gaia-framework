#!/usr/bin/env bats
# skill-argument-placeholders.bats
#
# Claude Code replaces $0, $1, $2 ... in a SKILL.md with the arguments the skill
# is started with, in code blocks too, and adds the arguments to the text only
# when no placeholder received one. A shell or awk "$1" in a skill therefore
# changes the command and hides the arguments from the agent. The guard reads
# every SKILL.md; the other tests run commands as an agent receives them.

load 'test_helper.bash'
load 'skill-text-helpers.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SKILLS="$SCRIPTS_DIR/../skills"
  KEY="E1-S1"
}
teardown() { common_teardown; }

_received() { # _received <skill> [argument...]
  local skill="$1"
  shift
  skill_as_received "$SKILLS/$skill/SKILL.md" "$@"
}

# ---------- the guard ----------

@test "no SKILL.md holds an unescaped dollar sign followed by a digit" {
  # There are no intended places today. To write a literal one, put a single
  # backslash in front of the dollar sign, or move the command into a script.
  run skill_dollar_digits "$SKILLS"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; false; }
  [ -z "$output" ]
}

@test "the guard covers all published skills and fails when it finds none" {
  local all s
  all="$(find "$SKILLS" -type f -name SKILL.md | wc -l)"
  [ "$all" -gt 100 ]
  for s in gaia-code-review gaia-dev-story gaia-create-story; do
    [ -f "$SKILLS/$s/SKILL.md" ] || { echo "missing $s" >&2; false; }
  done
  mkdir -p "$TEST_TMP/empty"
  run skill_dollar_digits "$TEST_TMP/empty"
  [ "$status" -eq 2 ]
  run skill_dollar_digits "$TEST_TMP/missing"
  [ "$status" -eq 2 ]
}

@test "the guard names file and line of each kind of place" {
  mkdir -p "$TEST_TMP/skills/one" "$TEST_TMP/skills/two" "$TEST_TMP/skills/clean"
  cat > "$TEST_TMP/skills/one/SKILL.md" <<'TXT'
---
name: one
---
ROUND="$(awk '$1 == "round_ordinal" { print $2 }' <<<"$_round_info")"
fine: $ARGUMENTS, ${1:-}, $HOME, costs 5$
if [ -e "$1" ]; then
TXT
  cat > "$TEST_TMP/skills/two/SKILL.md" <<'TXT'
if (length($0)>0) print
an escaped \$1 and a second, open $2
a doubled \\$1 does not escape
over $100
only escaped: \$1.00 and \$0
TXT
  printf 'nothing here\n' > "$TEST_TMP/skills/clean/SKILL.md"
  run skill_dollar_digits "$TEST_TMP/skills"
  [ "$status" -eq 1 ]
  [ "$(cut -d: -f1,2 <<<"$output" | tr '\n' ' ')" = \
    "one/SKILL.md:4 one/SKILL.md:6 two/SKILL.md:1 two/SKILL.md:2 two/SKILL.md:3 two/SKILL.md:4 " ] \
    || { printf '%s\n' "$output" >&2; false; }
}

# ---------- the text an agent receives ----------

@test "as received: the replacement follows the documented rules" {
  mkdir -p "$TEST_TMP/a" "$TEST_TMP/b" "$TEST_TMP/c"
  printf -- '---\nname: x\n---\n%s\n' 'a $0 b $1, c $9 d \$1 e \\$1 f $1x g $ARGUMENTS[2] h ${1:-}' > "$TEST_TMP/a/SKILL.md"
  run skill_as_received "$TEST_TMP/a/SKILL.md" K "two words" '$0&'
  [ "$status" -eq 0 ]
  [ "$output" = 'a K b two words, c $9 d $1 e \\two words f $1x g $0& h ${1:-}' ] || { echo "$output" >&2; false; }
  printf '%s\n' 'all: $ARGUMENTS' > "$TEST_TMP/b/SKILL.md"
  run skill_as_received "$TEST_TMP/b/SKILL.md" K --x y
  [ "$output" = 'all: K --x y' ] || { echo "$output" >&2; false; }
  printf '%s\n' 'body \$1 $5' > "$TEST_TMP/c/SKILL.md"
  run skill_as_received "$TEST_TMP/c/SKILL.md" K --x
  [ "$output" = $'body $1 $5\n\n\nARGUMENTS: K --x' ] || { echo "$output" >&2; false; }
  run skill_as_received "$TEST_TMP/missing.md" K
  [ "$status" -ne 0 ]
}

@test "review skills: the text keeps every argument and no command changes" {
  local s faults="" text plain line="$KEY --run-id round-20260101T120000Z-1 --worktree /tmp/tree"
  for s in gaia-code-review gaia-qa-tests gaia-test-automate gaia-test-review gaia-review-perf \
    gaia-performance-review gaia-review-mobile gaia-security-review; do
    plain="$(_received "$s")"
    [ -n "$plain" ]
    text="$(_received "$s" "$KEY")"
    [ "$text" = "$plain"$'\n\n\n'"ARGUMENTS: $KEY" ] || faults="$faults $s(1)"
    # shellcheck disable=SC2086
    text="$(_received "$s" $line)"
    [ "$text" = "$plain"$'\n\n\n'"ARGUMENTS: $line" ] || faults="$faults $s(5)"
  done
  [ -z "$faults" ] || { echo "changed text or lost arguments:$faults" >&2; false; }
}

# ---------- gaia-dev-story ----------

@test "dev-story: an accepted escalation leads to the push step, also with several arguments" {
  local root="$TEST_TMP/plugin" n state want
  mkdir -p "$root/scripts/review-common" "$root/skills/gaia-dev-story/scripts"
  printf '#!/bin/sh\nexit 0\n' > "$root/skills/gaia-dev-story/scripts/review-order.sh"
  printf '#!/bin/sh\nexit 1\n' > "$root/scripts/review-gate.sh"
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$SCRIPTS_DIR/review-common/register-write.sh" \
    > "$root/scripts/review-common/register-write.sh"
  chmod +x "$root/scripts/review-gate.sh" "$root/scripts/review-common/register-write.sh" \
    "$root/skills/gaia-dev-story/scripts/review-order.sh"

  export PROJECT_ROOT="$TEST_TMP/project"
  export PROJECT_PATH="$PROJECT_ROOT"
  export IMPLEMENTATION_ARTIFACTS="$PROJECT_ROOT/.gaia/artifacts/implementation-artifacts"
  export GAIA_STATE_DIR="$PROJECT_ROOT/.gaia/state"
  local dir="$IMPLEMENTATION_ARTIFACTS/epic-E1-demo/$KEY-demo" repo="$TEST_TMP/tree"
  mkdir -p "$dir/reviews" "$GAIA_STATE_DIR" "$repo"
  printf '%s\n' '---' "template: 'story'" "key: \"$KEY\"" 'title: "Demo"' 'status: review' 'epic: "E1"' '---' \
    '# Story: Demo' '' '## Acceptance Criteria' '' '- [ ] AC1: It works.' > "$dir/story.md"
  git -C "$repo" init -q
  git -C "$repo" -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m base
  "$SCRIPTS_DIR/review-common/register-write.sh" record-round --story "$KEY" \
    --run-id round-20260101T120000Z-1 --repo "$repo" --gate code-review=test >/dev/null

  for state in resolved:accept escalated; do
    want=push
    [ "$state" = resolved:accept ] || want=step-9a
    ST="$state" yq -i '.rounds[0].escalation.state = strenv(ST)' "$dir/reviews/findings-register-$KEY.yaml"
    for n in 1 3; do
      set -- "$KEY" --sprint sprint-1
      [ "$n" -eq 3 ] || set -- "$KEY"
      _received gaia-dev-story "$@" | awk '
        /^```bash/ { on = 1; b = ""; next }
        /^```/ { if (on && b ~ /^_target=step-9a/) printf "%s", b; on = 0; next }
        on { b = b $0 "\n" }' | sed "s/{story_key}/$KEY/g; s|{story_path}|$dir/story.md|g" > "$TEST_TMP/block.sh"
      [ -s "$TEST_TMP/block.sh" ]
      printf 'printf "%%s\\n" "$_target"\n' >> "$TEST_TMP/block.sh"
      run --separate-stderr env CLAUDE_PLUGIN_ROOT="$root" bash "$TEST_TMP/block.sh"
      [ "$output" = "$want" ] || { echo "$state, $n argument(s): $output $stderr" >&2; false; }
    done
  done
}

@test "dev-story: the File List is read the same with one argument and with several" {
  printf '%s\n' '### File List' '' '- `a/one.sh` (new)' '- ' '- b/two.sh' '' '## Findings' '' '- `c/no.sh`' > "$TEST_TMP/story.md"
  local n
  for n in 1 3; do
    set -- "$KEY" --sprint sprint-1
    [ "$n" -eq 3 ] || set -- "$KEY"
    _received gaia-dev-story "$@" | awk '
      /^[[:space:]]*_file_list="\$\(awk/ { on = 1 }
      on && !done { print }
      on && /\{story_file\}\)"/ { done = 1 }' | sed "s|{story_file}|$TEST_TMP/story.md|" > "$TEST_TMP/block.sh"
    [ -s "$TEST_TMP/block.sh" ]
    printf 'printf "%%s\\n" "$_file_list"\n' >> "$TEST_TMP/block.sh"
    run bash "$TEST_TMP/block.sh"
    [ "$status" -eq 0 ]
    [ "$output" = $'a/one.sh\nb/two.sh' ] || { printf '%s argument(s): %s\n' "$n" "$output" >&2; false; }
  done
}

# ---------- gaia-create-story ----------

@test "create-story: the check for an old flat story file works, also with several arguments" {
  local dir n
  for n in 1 3; do
    set -- "$KEY" --epic E1
    [ "$n" -eq 3 ] || set -- "$KEY"
    dir="$TEST_TMP/without-$n"
    mkdir -p "$dir"
    _write_flat_check "$dir" "$@"
    run --separate-stderr bash "$dir/block.sh"
    [ "$status" -eq 0 ] && [ "$output" = passed ] || { echo "no file, $n argument(s): $status $output $stderr" >&2; false; }
    dir="$TEST_TMP/with-$n"
    mkdir -p "$dir"
    printf 'old\n' > "$dir/$KEY-old.md"
    _write_flat_check "$dir" "$@"
    run --separate-stderr bash "$dir/block.sh"
    [ "$status" -eq 1 ] && [ -z "$output" ] || { echo "old file, $n argument(s): $status $output" >&2; false; }
    case "$stderr" in *"legacy flat file $dir/$KEY-old.md exists"*) ;; *) echo "$stderr" >&2; false ;; esac
  done
}

_write_flat_check() { # _write_flat_check <artifacts dir> [argument...]
  local dir="$1"
  shift
  { printf 'IMPLEMENTATION_ARTIFACTS="%s" STORY_KEY="%s" EPIC_DIR=epic-E1-demo SLUG=demo\n' "$dir" "$KEY"
    _received gaia-create-story "$@" | awk '/^# 3c\. Legacy-flat/ { on = 1 } /^# 4\. Scaffold/ { on = 0 } on'
    printf 'echo passed\n'; } > "$dir/block.sh"
  grep -q 'REFUSED: legacy flat file' "$dir/block.sh"
}

# ---------- gaia-ci-setup ----------

@test "ci-setup: the recorded stack is found, also with several arguments" {
  mkdir -p "$TEST_TMP/project/.gaia/config"
  printf 'runner: bats\ndetected-stack: python\ndetected-stack: node\n' > "$TEST_TMP/project/.gaia/config/test-environment.yaml"
  local n
  for n in 1 3; do
    set -- a b c
    [ "$n" -eq 3 ] || set -- a
    { printf '_stack=""\n'
      _received gaia-ci-setup "$@" | grep -F '[ -n "$_stack" ] || _stack='
      printf 'printf "%%s\\n" "$_stack"\n'; } > "$TEST_TMP/block.sh"
    run --separate-stderr env PROJECT_ROOT="$TEST_TMP/project" bash "$TEST_TMP/block.sh"
    [ "$status" -eq 0 ] && [ "$output" = python ] || { echo "$n argument(s): $status $output $stderr" >&2; false; }
  done
}
