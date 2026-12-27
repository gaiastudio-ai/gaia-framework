#!/usr/bin/env bats
# review-report-rounds.bats
#
# Review reports are kept per review round: round 1 keeps the plain name, round
# N (N >= 2) gets a -passN suffix, and every reader uses the latest round. A
# later-round Test Automation check of the same commit is a new report, so the
# findings register records it; a copied old report is still refused.

load 'test_helper.bash'
load 'skill-text-helpers.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  RES="$SCRIPTS_DIR/resolve-review-report-path.sh"
  REG="$SCRIPTS_DIR/review-common/register-write.sh"
  GEN="$SCRIPTS_DIR/review-summary-gen.sh"
  RETRO="$SCRIPTS_DIR/../skills/gaia-retro/scripts/review-extract.sh"
  CHECK="$SCRIPTS_DIR/../skills/gaia-test-automate/scripts/subcmd-check-merged.sh"
  SKILLS="$SCRIPTS_DIR/../skills"
  DOCS="$SCRIPTS_DIR/../../../documentation/commands"
  KEY="E1-S1"
  REPO="$TEST_TMP/tree"
  R1="round-20260101T120000Z-1"
  R2="round-20260101T130000Z-2"
  R3="round-20260101T140000Z-3"
  mkdir -p "$REPO/tests"
  _new_project project
  { printf '#!/usr/bin/env bats\n'
    printf '%s\n' '@''test "listed" {' '  true' '}'; } > "$REPO/tests/listed.bats"
  git -C "$REPO" init -q
  git -C "$REPO" config user.email t@example.com
  git -C "$REPO" config user.name t
  git -C "$REPO" config commit.gpgsign false
  git -C "$REPO" add -A
  git -C "$REPO" commit -qm base
  HEAD_X="$(git -C "$REPO" rev-parse HEAD)"
}
teardown() { common_teardown; }

# Use a new, empty project with one story, so no case needs to remove files.
_new_project() { # _new_project <folder name>
  export PROJECT_ROOT="$TEST_TMP/$1"
  export PROJECT_PATH="$PROJECT_ROOT"
  export IMPLEMENTATION_ARTIFACTS="$PROJECT_ROOT/.gaia/artifacts/implementation-artifacts"
  export GAIA_STATE_DIR="$PROJECT_ROOT/.gaia/state"
  STORY_DIR="$IMPLEMENTATION_ARTIFACTS/epic-E1-demo/$KEY-demo"
  STORY="$STORY_DIR/story.md"
  REVIEWS="$STORY_DIR/reviews"
  mkdir -p "$REVIEWS" "$GAIA_STATE_DIR"
  _story UNVERIFIED
}

_story() { # _story <verdict of every gate>
  {
    printf '%s\n' '---' "template: 'story'" "key: \"$KEY\"" 'title: "Demo"' 'status: review' 'epic: "E1"' '---' \
      '# Story: Demo' '' '## Acceptance Criteria' '' '- [ ] AC1: It works.' '' \
      '### File List' '' '- `tests/listed.bats`' '' '## Review Gate' '' \
      '| Review | Status | Report |' '|---|---|---|'
    local g
    for g in 'Code Review' 'QA Tests' 'Security Review' 'Test Automation' 'Test Review' 'Performance Review'; do
      printf '| %s | %s | — |\n' "$g" "$1"
    done
    printf '%s\n' '' '## Findings' '' '| # | Type | Severity | Finding | Suggested Action |' '|---|---|---|---|---|'
  } > "$STORY"
}

_ok() { [ "$status" -eq 0 ] || { printf 'exit %s: %s\n' "$status" "$output" >&2; return 1; }; }

_open_round() { # _open_round <run id> [gate]
  run "$REG" record-round --story "$KEY" --run-id "$1" --repo "$REPO" --gate "${2:-code-review}=test"
  _ok
}

_ordinal() { # prints the round_ordinal line's value
  "$REG" round-info --story "$KEY" "$@" 2>/dev/null | awk '$1 == "round_ordinal" { print $2 }'
}

_record() { # _record <run id> <gate> <report>
  run "$REG" record-run --story "$KEY" --run-id "$1" --gate "$2" --outcome completed
  _ok
  run "$REG" record-round-report --story "$KEY" --run-id "$1" --gate "$2" --report "$3" --verdict PASSED
}

_check_merged() { # _check_merged [extra args]; sets CM_REPORT
  printf 'test_execution:\n  tier_1:\n    placement: local\n    command: "bats tests/"\n    timeout_seconds: 60\n' \
    > "$TEST_TMP/config.yaml"
  run bash "$CHECK" "$KEY" --commit "$HEAD_X" --code-tree "$REPO" --story-file "$STORY" \
    --config "$TEST_TMP/config.yaml" --out-dir "$TEST_TMP/out" "$@"
  _ok
  CM_REPORT="$(sed -n 's/^report: //p' <<<"$output")"
  [ -f "$CM_REPORT" ]
}

# ---------- the same commit checked again in a later round ----------

@test "a later-round merged check of the same commit is recorded, and round 1 keeps its report" {
  _open_round "$R1" test-automate
  _check_merged --run-id "$R1" --round "$(_ordinal)"
  local first="$CM_REPORT" first_sum
  first_sum="$(cksum < "$first")"
  _record "$R1" test-automate "$first"
  _ok
  run "$REG" complete-round --story "$KEY" --run-id "$R1" --repo "$REPO"
  _ok

  _open_round "$R2" test-automate
  _check_merged --run-id "$R2" --round "$(_ordinal)"
  [ "$CM_REPORT" != "$first" ]
  case "$CM_REPORT" in *-check-merged-report-pass2.md) ;; *) echo "got $CM_REPORT" >&2; false ;; esac
  grep -qF "$R2" "$CM_REPORT"
  _record "$R2" test-automate "$CM_REPORT"
  _ok
  [ "$(cksum < "$first")" = "$first_sum" ]
}

@test "two merged checks of the same commit without a run id still give different reports" {
  _check_merged
  local before; before="$(cat "$CM_REPORT")"
  _check_merged
  [ "$(cat "$CM_REPORT")" != "$before" ]
}

@test "the round 1 merged report under a round 2 name is still refused" {
  _open_round "$R1" test-automate
  _check_merged --run-id "$R1" --round 1
  local first="$CM_REPORT"
  _record "$R1" test-automate "$first"
  _ok
  _open_round "$R2" test-automate
  cp "$first" "${first%.md}-pass2.md"
  _record "$R2" test-automate "${first%.md}-pass2.md"
  [ "$status" -eq 1 ]
  grep -qF 'already recorded on another round' <<<"$output"
}

@test "merged check refuses a bad --round or --run-id before anything is written" {
  local v
  for v in "--round 0" "--round x" "--round 02" "--run-id a/b"; do
    # shellcheck disable=SC2086 # option and value
    run bash "$CHECK" "$KEY" --commit "$HEAD_X" --code-tree "$REPO" --story-file "$STORY" \
      --config "$TEST_TMP/none.yaml" --out-dir "$TEST_TMP/out" $v
    [ "$status" -eq 1 ]
    grep -qF -- "${v%% *} must be" <<<"$output"
  done
  [ ! -e "$TEST_TMP/out" ]
}

# ---------- resolver ----------

@test "resolver: --round N suffixes the report from round 2 on" {
  local t
  for t in code-review qa-tests test-review test-automate-review performance-review security-review mobile-review; do
    [ "$("$RES" --key "$KEY" --type "$t")" = "$REVIEWS/$t-$KEY.md" ]
    [ "$("$RES" --key "$KEY" --type "$t" --round 1)" = "$REVIEWS/$t-$KEY.md" ]
    [ "$("$RES" --key "$KEY" --type "$t" --round 2)" = "$REVIEWS/$t-$KEY-pass2.md" ]
    [ "$("$RES" --key "$KEY" --type "$t" --round 13)" = "$REVIEWS/$t-$KEY-pass13.md" ]
  done
}

@test "resolver: --round suffixes the flat path of a legacy story too" {
  mv "$STORY" "$IMPLEMENTATION_ARTIFACTS/$KEY-demo.md"
  [ "$("$RES" --key "$KEY" --type code-review --round 3)" = "$IMPLEMENTATION_ARTIFACTS/code-review-$KEY-pass3.md" ]
}

@test "resolver: --round never suffixes the findings register" {
  [ "$("$RES" --key "$KEY" --type findings-register --round 2)" = "$REVIEWS/findings-register-$KEY.yaml" ]
}

@test "resolver: --round refuses anything but a positive whole number" {
  local v
  for v in 0 -1 x 1.5 02 ""; do
    run "$RES" --key "$KEY" --type code-review --round "$v"
    [ "$status" -eq 1 ]
    grep -qF -- '--round must be a positive whole number' <<<"$output"
  done
}

# ---------- round_ordinal ----------

@test "round_ordinal: an open round gives its own number, a finished one the next" {
  _open_round "$R1"
  [ "$(_ordinal)" = 1 ]
  printf 'one\n' > "$REVIEWS/code-review-$KEY.md"
  _record "$R1" code-review "$REVIEWS/code-review-$KEY.md"
  _ok
  run "$REG" complete-round --story "$KEY" --run-id "$R1" --repo "$REPO"
  _ok
  [ "$(_ordinal)" = 2 ]
  [ "$("$RES" --key "$KEY" --type code-review --round "$(_ordinal)")" = "$REVIEWS/code-review-$KEY-pass2.md" ]
  _open_round "$R2"
  [ "$(_ordinal)" = 2 ]
  # Opening round 3 supersedes round 2.
  _open_round "$R3"
  [ "$(_ordinal)" = 3 ]
  # A named round reports its own number.
  [ "$(_ordinal --run-id "$R1")" = 1 ]
  [ "$(_ordinal --run-id "$R3")" = 3 ]
}

@test "round_ordinal: an abandoned round keeps its number, so its reports are not replaced" {
  _open_round "$R1"
  run "$REG" abandon-round --story "$KEY" --run-id "$R1" --reason "stopped"
  _ok
  # Only abandoned rounds: exit 1 as before, but the next number is still given.
  run "$REG" round-info --story "$KEY"
  [ "$status" -eq 1 ]
  [ "$(_ordinal)" = 2 ]
  _open_round "$R2"
  [ "$(_ordinal)" = 2 ]
  run "$REG" abandon-round --story "$KEY" --run-id "$R2" --reason "stopped"
  _ok
  [ "$(_ordinal)" = 3 ]
}

@test "round_ordinal: no register gives exit 1 and no line" {
  run "$REG" round-info --story "$KEY"
  [ "$status" -eq 1 ]
  local out="$output"
  run ! grep -q round_ordinal <<<"$out"
}

# The report-path block of a skill as a review agent receives it after a start
# with the given arguments, with the {story_key} placeholder filled in.
_skill_path_block() { # _skill_path_block <skill> [argument...]
  local skill="$1"
  shift
  skill_as_received "$SKILLS/$skill/SKILL.md" "$@" | awk '
    /^[[:space:]]*```bash/ { on = 1; b = ""; next }
    /^[[:space:]]*```/     { if (on && b ~ /REPORT_PATH="\$\(/ && !done) { printf "%s", b; done = 1 } on = 0; next }
    on { b = b $0 "\n" }
  ' | sed "s/{story_key}/$KEY/g"
}

REVIEW_SKILLS="gaia-code-review:code-review gaia-qa-tests:qa-tests gaia-test-review:test-review
  gaia-review-perf:performance-review gaia-performance-review:performance-review
  gaia-test-automate:test-automate-review gaia-security-review:security-review gaia-review-mobile:mobile-review"

# Write the block to a file, followed by a line that prints the path.
_write_block() { # _write_block <skill> [argument...]
  local block
  block="$(_skill_path_block "$@")"
  [ -n "$block" ] || return 1
  printf '%s\nprintf "%%s\\n" "$REPORT_PATH"\n' "$block" > "$TEST_TMP/block.sh"
}

# Run the block the way an agent does: no "set -e", so a failed command must
# stop the block itself.
_run_block() { # _run_block [plugin root]
  run --separate-stderr env CLAUDE_PLUGIN_ROOT="${1:-$SCRIPTS_DIR/..}" bash "$TEST_TMP/block.sh"
}

# Check one skill's block without a round, in round 2 and with a broken
# register, each in a new project; prints one line per fault.
_check_path_block() { # _check_path_block <skill> <report type> [argument...]
  local s="$1" t="$2"
  shift 2
  _write_block "$s" "$@" || { echo "$s ($#): no report path block"; return 0; }
  _new_project "$s-$t-$#-none"
  _run_block
  [ "$status" -eq 0 ] && [ "$output" = "$REVIEWS/$t-$KEY.md" ] \
    || echo "$s ($#) round 1: $status $output $stderr"
  _new_project "$s-$t-$#-two"
  _open_round "$R1"
  _open_round "$R2"
  _run_block
  [ "$status" -eq 0 ] && [ "$output" = "$REVIEWS/$t-$KEY-pass2.md" ] \
    || echo "$s ($#) round 2: $status $output $stderr"
  # An unreadable register must stop the write, not fall back to round 1.
  _new_project "$s-$t-$#-bad"
  printf 'not: [a register\n' > "$REVIEWS/findings-register-$KEY.yaml"
  _run_block
  [ "$status" -ne 0 ] && [ -z "$output" ] && [ -n "$stderr" ] \
    || echo "$s ($#) bad register: $status $output $stderr"
}

@test "each review skill's path block, as received with one argument, names the right round" {
  local pair faults=""
  for pair in $REVIEW_SKILLS; do
    faults="$faults$(_check_path_block "${pair%%:*}" "${pair#*:}" "$KEY")"
  done
  [ -z "$faults" ] || { printf '%s\n' "$faults" >&2; false; }
}

@test "each review skill's path block, as received with several arguments, names the right round" {
  local pair fault faults=""
  for pair in $REVIEW_SKILLS; do
    fault="$(_check_path_block "${pair%%:*}" "${pair#*:}" "$KEY" --run-id "$R2" --worktree "$REPO")"
    faults="$faults${fault:+$fault
}"
  done
  [ -z "$faults" ] || { printf '%s' "$faults" >&2; false; }
}

@test "each review skill's path block stops when no valid round number is given" {
  local pair value root="$TEST_TMP/plugin"
  mkdir -p "$root/scripts/review-common"
  # The real path resolver with a register script that succeeds with a bad value.
  printf '#!/usr/bin/env bash\nexec "%s" "$@"\n' "$RES" > "$root/scripts/resolve-review-report-path.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s" "$BAD_ROUND"\n' > "$root/scripts/review-common/register-write.sh"
  chmod +x "$root/scripts/resolve-review-report-path.sh" "$root/scripts/review-common/register-write.sh"
  for pair in $REVIEW_SKILLS; do
    _write_block "${pair%%:*}" "$KEY"
    for value in "" 0 two; do
      export BAD_ROUND="$value"
      _run_block "$root"
      [ "$status" -ne 0 ] && [ -z "$output" ] && [ -n "$stderr" ] \
        || { echo "${pair%%:*} with '$value': $status $output" >&2; false; }
    done
  done
}

@test "each review skill's path block never reuses an existing report when all rounds were abandoned" {
  local pair s t
  for pair in $REVIEW_SKILLS; do
    s="${pair%%:*}" t="${pair#*:}"
    _write_block "$s" "$KEY" --run-id "$R2"
    _new_project "$s-abandoned"
    _open_round "$R1"
    printf 'round 1\n' > "$REVIEWS/$t-$KEY.md"
    run "$REG" abandon-round --story "$KEY" --run-id "$R1" --reason "stopped"
    _ok
    _run_block
    [ "$status" -eq 0 ] && [ "$output" = "$REVIEWS/$t-$KEY-pass2.md" ] \
      || { echo "$s: $status $output $stderr" >&2; false; }
    # That name is taken too, and no round is open: stop and name the file.
    printf 'earlier\n' > "$REVIEWS/$t-$KEY-pass2.md"
    _run_block
    [ "$status" -ne 0 ] && [ -z "$output" ] || { echo "$s, name taken: $status $output" >&2; false; }
    case "$stderr" in *"$REVIEWS/$t-$KEY-pass2.md"*) ;; *) echo "$s: $stderr" >&2; false ;; esac
    # In a new round the number is that round's own again.
    _open_round "$R2"
    _run_block
    [ "$status" -eq 0 ] && [ "$output" = "$REVIEWS/$t-$KEY-pass2.md" ] \
      || { echo "$s, new round: $status $output $stderr" >&2; false; }
  done
}

# ---------- one value of round-info, and its exit codes ----------

@test "round-info --field: prints only the value, and round 1 when no round is recorded" {
  run --separate-stderr "$REG" round-info --story "$KEY" --field round_ordinal
  [ "$status" -eq 0 ]
  [ "$output" = 1 ]
  run --separate-stderr "$REG" round-info --story "$KEY" --field escalation_state
  [ "$status" -eq 0 ]
  [ "$output" = none ]
  _open_round "$R1"
  _open_round "$R2"
  run --separate-stderr "$REG" round-info --field round_ordinal --story "$KEY"
  [ "$status" -eq 0 ]
  [ "$output" = 2 ]
  run --separate-stderr "$REG" round-info --story "$KEY" --run-id "$R1" --field round_ordinal
  [ "$status" -eq 0 ]
  [ "$output" = 1 ]
}

@test "round-info --field: rounds that were all abandoned still count" {
  _open_round "$R1"
  run "$REG" abandon-round --story "$KEY" --run-id "$R1" --reason "stopped"
  _ok
  run --separate-stderr "$REG" round-info --story "$KEY" --field round_ordinal
  [ "$status" -eq 0 ]
  [ "$output" = 2 ]
}

@test "round-info: exit 1 means only that no round is recorded, every error exits 2" {
  run "$REG" round-info --story "$KEY"
  [ "$status" -eq 1 ]
  # A named round that is not recorded has no number to give.
  run --separate-stderr "$REG" round-info --story "$KEY" --run-id "$R1" --field round_ordinal
  [ "$status" -eq 2 ]
  [ -z "$output" ]
  _open_round "$R1"
  local args
  for args in "--story $KEY --run-id $R3" "--story $KEY --run-id bad" "--story $KEY --run-id" \
    "--story $KEY --field" "--story $KEY --field status" "--story $KEY --other" "--story ../x" "" \
    "--story $KEY --report-type code-review" "--story $KEY --field escalation_state --report-type code-review" \
    "--story $KEY --field round_ordinal --report-type"; do
    # shellcheck disable=SC2086
    run --separate-stderr "$REG" round-info $args
    [ "$status" -eq 2 ] && [ -z "$output" ] && [ -n "$stderr" ] \
      || { echo "round-info $args: $status $output $stderr" >&2; false; }
  done
}

# ---------- readers use the latest round ----------

@test "summary: links the highest round, not the plain round 1 name" {
  _story PASSED
  local t n
  for t in code-review qa-tests security-review test-automate-review test-review performance-review; do
    for n in "" -pass2 -pass10 -pass11-draft; do printf 'x\n' > "$REVIEWS/$t-$KEY$n.md"; done
  done
  run "$GEN" --story "$KEY" --output "$TEST_TMP/summary.md"
  _ok
  for t in code-review qa-tests security-review test-automate-review test-review performance-review; do
    grep -qF "**Report:** [$REVIEWS/$t-$KEY-pass10.md]" "$TEST_TMP/summary.md"
  done
  run ! grep -q "MISSING" "$TEST_TMP/summary.md"
  # Neither the first nor the last name in sorted order is a safe choice.
  rm -f "$REVIEWS/qa-tests-$KEY-pass10.md"
  printf 'x\n' > "$REVIEWS/qa-tests-$KEY-pass3.md"
  run "$GEN" --story "$KEY" --output "$TEST_TMP/summary.md"
  _ok
  grep -qF "**Report:** [$REVIEWS/qa-tests-$KEY-pass3.md]" "$TEST_TMP/summary.md"
}

@test "summary: a later round in the story folder wins over a flat round 1 report" {
  _story PASSED
  printf 'x\n' > "$IMPLEMENTATION_ARTIFACTS/code-review-$KEY.md"
  printf 'x\n' > "$REVIEWS/code-review-$KEY-pass2.md"
  printf 'x\n' > "$REVIEWS/qa-tests-$KEY.md"
  run "$GEN" --story "$KEY" --output "$TEST_TMP/summary.md"
  _ok
  grep -qF "[$REVIEWS/code-review-$KEY-pass2.md]" "$TEST_TMP/summary.md"
  grep -qF "[$REVIEWS/qa-tests-$KEY.md]" "$TEST_TMP/summary.md"
}

@test "retro: counts each gate once per story, from its latest round" {
  local t n
  for t in code-review qa-tests test-review; do
    for n in ":FAILED" "-pass2:FAILED" "-pass10:PASSED"; do
      printf -- '---\nsprint_id: "sprint-1"\n---\n**Verdict: %s**\n' "${n#*:}" > "$REVIEWS/$t-$KEY${n%%:*}.md"
    done
  done
  # Another story whose key starts the same way is counted on its own.
  mkdir -p "$IMPLEMENTATION_ARTIFACTS/epic-E1-demo/E1-S10-x/reviews"
  printf -- '---\nsprint_id: "sprint-1"\n---\n**Verdict: FAILED**\n' \
    > "$IMPLEMENTATION_ARTIFACTS/epic-E1-demo/E1-S10-x/reviews/code-review-E1-S10.md"
  run "$RETRO" --impl-dir "$IMPLEMENTATION_ARTIFACTS" --sprint-id sprint-1
  _ok
  [ "$(grep -c "$KEY[-. ]" <<<"$output")" -eq 3 ]
  [ "$(grep -c "$KEY-pass10.md | PASSED" <<<"$output")" -eq 3 ]
  [ "$(grep -c "code-review-E1-S10.md | FAILED" <<<"$output")" -eq 1 ]
}

# ---------- documentation ----------

@test "skills: no per-story review skill documents overwriting its report" {
  local s
  for s in gaia-code-review gaia-performance-review gaia-qa-tests gaia-test-review gaia-review-mobile \
    gaia-review-perf gaia-test-automate gaia-security-review; do
    run ! grep -nE 'overwrites\*\* the existing review file|No append, no version-suffix|overwrites the prior `\{story_key\}' "$SKILLS/$s/SKILL.md"
    grep -qF 'Reports of earlier rounds are kept' "$SKILLS/$s/SKILL.md" || { echo "$s: rule missing" >&2; false; }
  done
}

@test "skills: the plan file and the per-story mirrors are never round-suffixed" {
  grep -qF 'The plan file is never round-suffixed' "$SKILLS/gaia-test-automate/SKILL.md"
  local s
  for s in gaia-qa-tests gaia-test-review; do
    grep -F '**Per-story test-artifacts mirror.**' "$SKILLS/$s/SKILL.md" | grep -qF 'never round-suffixed'
  done
  run ! grep -n 'resolve-test-artifact-per-story.sh.*--round' "$SKILLS"/*/SKILL.md
}

@test "skills: the mobile report has a type-first name" {
  run ! grep -n '{story_key}-mobile-review.md' "$SKILLS/gaia-review-mobile/SKILL.md"
  grep -qF 'mobile-review-{story_key}.md' "$SKILLS/gaia-review-mobile/SKILL.md"
}

@test "run-all-reviews: passes the round to the merged check and names the latest-round rule" {
  local f="$SKILLS/gaia-run-all-reviews/SKILL.md"
  grep -F -- '--check-merged --commit <sha> --code-tree {code_tree}' "$f" | grep -qF -- '--run-id {run_id} --round {round_ordinal}'
  grep -qF -- '-passN' "$f"
}

@test "docs: every review command page says earlier reports are kept" {
  local p
  for p in review-code review-qa review-test review-perf review-mobile review-all test-automate; do
    grep -qF 'Reports of earlier rounds are kept' "$DOCS/gaia-$p.html" || { echo "$p" >&2; false; }
  done
}

# ---------- reports named by date ----------

# _keeps_same_day_reports <skill> <documented path without .md> — the skill
# writes its report to that date-named path, and a second report of the same day
# gets a -2 suffix instead of replacing the first. A missing file is a failure.
_keeps_same_day_reports() {
  local f="$SKILLS/$1/SKILL.md" name="${2##*/}" rule
  [ -f "$f" ] || { echo "$1: SKILL.md is missing" >&2; return 1; }
  grep -qxF -- "$2.md" "$f" || { echo "$1: report path $2.md is missing" >&2; return 1; }
  rule="$(grep -F 'If the file already exists for the same day' "$f")" \
    || { echo "$1: same-day rule is missing" >&2; return 1; }
  grep -F 'write to a suffix-incremented filename' <<<"$rule" | grep -qF -- "\`$name-2.md\`" \
    || { echo "$1: same-day rule does not name $name-2.md" >&2; return 1; }
}

@test "skills: the accessibility review names its report by date and keeps same-day reports" {
  _keeps_same_day_reports gaia-review-a11y '{test_artifacts}/accessibility-review-{date}'
}

@test "skills: the API review names its report by date and keeps same-day reports" {
  _keeps_same_day_reports gaia-review-api '{planning_artifacts}/api-design-review-{date}'
}

@test "skills: the dependency review names its report by date and keeps same-day reports" {
  _keeps_same_day_reports gaia-review-deps '{test_artifacts}/dependency-audit-{date}'
}

@test "skills: the security review names its report by date and keeps same-day reports" {
  _keeps_same_day_reports gaia-review-security '{planning_artifacts}/security-review-{date}'
}
