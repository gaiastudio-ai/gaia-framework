#!/usr/bin/env bats
# macos-bash32-job.bats — the macOS bash 3.2 tests of plugin-ci.yml cannot lose
# a test file unnoticed, and the required check `macos-bash32` is green only
# when all of them passed.
#
# Nothing skips here: a missing workflow, list or tool is a failure.

load 'test_helper.bash'

setup() {
  common_setup
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd -P)"
  WORKFLOW="$REPO_ROOT/.github/workflows/plugin-ci.yml"
  LIST="$REPO_ROOT/.github/scripts/macos-bash32-tests.txt"
  CHECK="$REPO_ROOT/.github/scripts/check-macos-bash32-tests.sh"
  local needed
  for needed in "$WORKFLOW" "$LIST" "$CHECK"; do
    [ -f "$needed" ] || { echo "missing: $needed"; return 1; }
  done
  command -v yq > /dev/null
  command -v jq > /dev/null
  COPY="$TEST_TMP/workflow.yml"
  # The file whose loss the reported defect did not notice.
  VICTIM="plugins/gaia/tests/review-gate-proof-of-execution.bats"
  VICTIM_LINE="          bats $VICTIM"
}
teardown() { common_teardown; }

# --- helpers ---

# Copy the workflow and put <text> in place of the line that runs VICTIM.
replace_victim() {
  [ "$(grep -cxF "$VICTIM_LINE" "$WORKFLOW")" -eq 1 ]
  OLD="$VICTIM_LINE" NEW="$1" awk '$0 == ENVIRON["OLD"] { if (ENVIRON["NEW"] != "") print ENVIRON["NEW"]; next } { print }' \
    "$WORKFLOW" > "$COPY"
  if cmp -s "$WORKFLOW" "$COPY"; then return 1; fi
}

# Copy the workflow and change it with a yq expression.
edit_workflow() {
  yq "$1" "$WORKFLOW" > "$COPY"
  [ "$(yq -o=json "$COPY" | jq -S . | cksum)" != "$(yq -o=json "$WORKFLOW" | jq -S . | cksum)" ]
}

# The check must refuse the copy and name the lost file.
expect_lost() {
  run bash "$CHECK" --workflow "$COPY"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$1 is on the list but no macOS bash 3.2 job runs it"* ]] || false
}

job() { yq -o=json ".jobs.\"$1\"" "$WORKFLOW"; }

# simulate <job> [VAR=VALUE...] — run the test steps with a stand-in for bats.
simulate() {
  local name="$1"; shift
  run env ${1+"$@"} bash "$CHECK" --simulate "$name"
}

# --- the recorded list ---

@test "list: the jobs run exactly the files on the recorded list" {
  run bash "$CHECK"
  echo "$output"
  [ "$status" -eq 0 ]
  [[ "$output" == *"OK: all "*" entries"* ]] || false
}

@test "list: this file and the component partitions are recorded" {
  grep -qxF 'plugins/gaia/tests/macos-bash32-job.bats' "$LIST"
  local component path
  for component in scripts-lib scripts-sprint; do
    while IFS= read -r path; do
      grep -qxF "plugins/gaia/tests/$path" "$LIST" || { echo "not on the list: $path"; return 1; }
    done < <(awk -F '\t' -v c="$component" '$1 == c { print $2 }' "$BATS_TEST_DIRNAME/component-manifest.tsv")
  done
}

@test "list: a pull request that changes only the list starts this workflow" {
  [ "$(yq '.on.pull_request.paths[] | select(. == ".github/scripts/**")' "$WORKFLOW")" = ".github/scripts/**" ]
}

@test "lost file: a removed line is found and the file is named" {
  replace_victim ""
  expect_lost "$VICTIM"
}

@test "lost file: a removed component partition is found" {
  grep -vF 'run-component-tests.sh scripts-sprint' "$WORKFLOW" > "$COPY"
  local first
  first="$(awk -F '\t' '$1 == "scripts-sprint" { print $2; exit }' "$BATS_TEST_DIRNAME/component-manifest.tsv")"
  expect_lost "plugins/gaia/tests/$first"
}

@test "lost file: a name in a comment or an echo does not count" {
  replace_victim "          # bats $VICTIM"
  expect_lost "$VICTIM"
  replace_victim "          echo \"bats $VICTIM\""
  expect_lost "$VICTIM"
}

@test "lost file: a line that is never reached does not count" {
  replace_victim "          if false; then bats $VICTIM; fi"
  expect_lost "$VICTIM"
  replace_victim "          exit 0
$VICTIM_LINE"
  expect_lost "$VICTIM"
}

@test "lost file: a narrowed run of the file does not count" {
  replace_victim "          bats -f 'one test' $VICTIM"
  expect_lost "$VICTIM"
  replace_victim "          bats --filter-tags 'fast' $VICTIM"
  expect_lost "$VICTIM"
}

@test "lost file: a run in another job does not count" {
  local own_job
  for own_job in cross-platform-portability bats-shard; do
    replace_victim ""
    VICTIM="$VICTIM" OTHER="$own_job" yq -i \
      '.jobs[strenv(OTHER)].steps += [{"name": "extra", "run": "bats " + strenv(VICTIM)}]' "$COPY"
    expect_lost "$VICTIM"
  done
}

@test "lost file: a line in the collecting job does not count and is reported" {
  replace_victim ""
  VICTIM="$VICTIM" yq -i '.jobs."macos-bash32".steps += [{"run": "bats " + strenv(VICTIM)}]' "$COPY"
  expect_lost "$VICTIM"
  [[ "$output" == *"it only collects results"* ]] || false
}

@test "lost file: a step with a condition or an ignored failure does not count" {
  local extra
  for extra in 'if: "false"' 'if: github.event_name == "push"' 'continue-on-error: true'; do
    replace_victim ""
    VICTIM="$VICTIM" EXTRA="$extra" yq -i \
      '.jobs."macos-bash32-suites".steps += [{"run": "bats " + strenv(VICTIM)} * env(EXTRA)]' "$COPY"
    [ "$(yq '.jobs."macos-bash32-suites".steps[-1] | length' "$COPY")" -eq 2 ]
    expect_lost "$VICTIM"
  done
}

@test "lost file: a job that can be skipped, ignored or left out does not count" {
  edit_workflow '.jobs."macos-bash32-suites".if = "false"'
  expect_lost "$VICTIM"
  edit_workflow '.jobs."macos-bash32-suites"."continue-on-error" = true'
  expect_lost "$VICTIM"
  edit_workflow '.jobs."macos-bash32-suites"."runs-on" = "ubuntu-latest"'
  expect_lost "$VICTIM"
  edit_workflow '.jobs."macos-bash32".needs = ["diff-classify", "macos-bash32-race"]'
  expect_lost "$VICTIM"
}

@test "lost file: the race test and the flock test are recorded with their test names" {
  edit_workflow 'del(.jobs."macos-bash32-race".steps[-1])'
  run bash "$CHECK" --workflow "$COPY"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"concurrent-sprint-lifecycle-scoped.bats (only the tests matching: mixed parallel resolves"* ]] || false
  edit_workflow 'del(.jobs."macos-bash32-suites".steps[-1])'
  run bash "$CHECK" --workflow "$COPY"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"lock-helper.bats (only the tests matching: flock identity check"* ]] || false
}

@test "list: an entry taken off the list alone is found and named" {
  grep -vxF "$VICTIM" "$LIST" > "$TEST_TMP/list"
  run bash "$CHECK" --list "$TEST_TMP/list"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$VICTIM runs in a macOS bash 3.2 job but is not on the list"* ]] || false
}

@test "list: a file deleted from the repository is found and named" {
  local root="$TEST_TMP/repo"
  mkdir -p "$root/.github/workflows" "$root/.github/scripts" "$root/t"
  cat > "$root/.github/workflows/plugin-ci.yml" <<'YML'
jobs:
  parts:
    runs-on: macos-latest
    steps:
      - run: |
          bats t/a.bats
          bats t/b.bats
  macos-bash32:
    needs: [parts]
    runs-on: ubuntu-latest
    steps:
      - run: echo done
YML
  touch "$root/t/a.bats" "$root/t/b.bats"
  printf 't/a.bats\nt/b.bats\n' > "$root/.github/scripts/macos-bash32-tests.txt"
  run bash "$CHECK" --root "$root"
  echo "$output"
  [ "$status" -eq 0 ]
  mv "$root/t/b.bats" "$root/t/gone"
  run bash "$CHECK" --root "$root"
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"t/b.bats is on the list but not in the repository"* ]] || false
  # Also when its line goes too and only the list still names it.
  grep -v 'b.bats' "$root/.github/workflows/plugin-ci.yml" > "$COPY"
  run bash "$CHECK" --root "$root" --workflow "$COPY"
  [ "$status" -eq 1 ]
  [[ "$output" == *"t/b.bats is on the list but not in the repository"* ]] || false
}

@test "list: a missing workflow, list or entry set is a failure, not a pass" {
  run bash "$CHECK" --workflow "$TEST_TMP/none.yml"
  [ "$status" -eq 2 ]
  [[ "$output" == *"workflow not found"* ]] || false
  run bash "$CHECK" --list "$TEST_TMP/none.txt"
  [ "$status" -eq 2 ]
  [[ "$output" == *"list not found"* ]] || false
  printf '# only a comment\n\n' > "$TEST_TMP/empty.txt"
  run bash "$CHECK" --list "$TEST_TMP/empty.txt"
  [ "$status" -eq 2 ]
  [[ "$output" == *"the list is empty"* ]] || false
}

# --- the required check ---

# collect <classify> <change type> <suites> <race> — run the collecting job's
# own step from the workflow, with these values in place of the expressions.
collect() {
  local line value
  local vars=()
  while IFS= read -r line; do
    case "${line#*=}" in
      '${{ needs.diff-classify.result }}')              value="$1" ;;
      '${{ needs.diff-classify.outputs.change_type }}') value="$2" ;;
      '${{ needs.macos-bash32-suites.result }}')        value="$3" ;;
      '${{ needs.macos-bash32-race.result }}')          value="$4" ;;
      *) echo "unexpected value: $line"; return 1 ;;
    esac
    vars+=("${line%%=*}=$value")
  done < <(job macos-bash32 | jq -r '.steps[-1].env | to_entries[] | "\(.key)=\(.value)"')
  [ "${#vars[@]}" -eq 4 ]
  job macos-bash32 | jq -r '.steps[-1].run' > "$TEST_TMP/collect.sh"
  run env "${vars[@]}" bash -c 'cd "$1" && bash -e "$2"' _ "$REPO_ROOT" "$TEST_TMP/collect.sh"
}

@test "required check: successful when all parts succeeded" {
  collect success code success success
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "required check: successful when the change is docs-only" {
  collect success docs-only skipped skipped
  echo "$output"
  [ "$status" -eq 0 ]
}

@test "required check: every other result of a part fails" {
  local change bad
  for change in code docs-only ""; do
    for bad in failure cancelled skipped "" unknown; do
      collect success "$change" "$bad" success
      [ "$status" -eq 1 ] || { echo "suites '$bad' passed for '$change'"; return 1; }
      collect success "$change" success "$bad"
      [ "$status" -eq 1 ] || { echo "race '$bad' passed for '$change'"; return 1; }
      [ "$bad" = "skipped" ] && [ "$change" = "docs-only" ] && continue
      collect success "$change" "$bad" "$bad"
      [ "$status" -eq 1 ] || { echo "both '$bad' passed for '$change'"; return 1; }
    done
    collect success "$change" skipped cancelled
    [ "$status" -eq 1 ]
    collect success "$change" failure skipped
    [ "$status" -eq 1 ]
  done
}

@test "required check: a change classification that did not succeed fails" {
  local bad
  for bad in failure cancelled skipped ""; do
    collect "$bad" "" skipped skipped
    [ "$status" -eq 1 ] || { echo "classification '$bad' passed"; return 1; }
    collect "$bad" docs-only skipped skipped
    [ "$status" -eq 1 ] || { echo "classification '$bad' passed with docs-only"; return 1; }
  done
}

@test "required check: the decision script refuses missing arguments" {
  run bash "$REPO_ROOT/.github/scripts/macos-bash32-result.sh"
  [ "$status" -eq 1 ]
  run bash "$REPO_ROOT/.github/scripts/macos-bash32-result.sh" success docs-only
  [ "$status" -eq 1 ]
  run bash "$REPO_ROOT/.github/scripts/macos-bash32-result.sh" success docs-only race
  [ "$status" -eq 1 ]
}

@test "required check: keeps its name, always runs and waits for every part" {
  # A required job that is skipped counts as passed, so nothing may skip it.
  job macos-bash32 | jq -e '
    .name == "macos-bash32" and .if == "always()" and ."runs-on" == "ubuntu-latest"
    and (.needs | sort) == ["diff-classify", "macos-bash32-race", "macos-bash32-suites"]
    and (has("continue-on-error") | not)
    and all(.steps[]; (has("if") or has("continue-on-error")) | not)'
  [ "$(yq '[.jobs[] | select(.name == "macos-bash32")] | length' "$WORKFLOW")" -eq 1 ]
}

# --- the parts ---

@test "parts: no higher time limit, and one failed part does not stop the other" {
  local part
  for part in macos-bash32-suites macos-bash32-race; do
    job "$part" | jq -e --arg if "needs.diff-classify.outputs.change_type != 'docs-only'" '
      ."timeout-minutes" == 70 and ."runs-on" == "macos-latest" and .if == $if
      and (.needs | if type == "array" then . else [.] end) == ["diff-classify"]
      and all(., .steps[]; has("continue-on-error") | not)'
  done
  job macos-bash32-race | jq -e '.strategy."fail-fast" == false'
}

@test "parts: both prepare the runner with the same steps" {
  # Everything before the first step that runs tests.
  local suites race
  suites="$(job macos-bash32-suites | jq -S '.steps[0:6]')"
  race="$(job macos-bash32-race | jq -S '.steps[0:-1]')"
  diff <(echo "$suites") <(echo "$race")
  local need
  for need in 'BSD tools are in use' 'brew install bats-core jq' 'brew install yq' '>> \"$GITHUB_ENV\"' 'PyYAML jsonschema'; do
    grep -qF "$need" <<< "$race" || { echo "missing: $need"; return 1; }
  done
}

@test "race: the parts together run the test 50 times" {
  local parts runs calls
  parts="$(job macos-bash32-race | jq '.strategy.matrix.part | unique | length')"
  runs="$(job macos-bash32-race | jq -r '.steps[-1].env.RACE_RUNS')"
  [ "$((parts * runs))" -eq 50 ]
  simulate macos-bash32-race
  echo "$output"
  [ "$status" -eq 0 ]
  # Each call: the race test alone, with the flag that makes it check the shell.
  calls="$(grep -c "^CALL	plugins/gaia/tests/concurrent-sprint-lifecycle-scoped.bats	mixed parallel resolves and appends preserve all updates	1$" <<< "$output")"
  [ "$calls" -eq "$runs" ]
  [ "$(grep -c '^CALL' <<< "$output")" -eq "$runs" ]
  # The name still selects exactly one test.
  [ "$(bats --count -f 'mixed parallel resolves and appends preserve all updates' \
    "$BATS_TEST_DIRNAME/concurrent-sprint-lifecycle-scoped.bats")" -eq 1 ]
}

@test "race: a failure, a skip or an empty plan stops the part, in the last run too" {
  local from
  for from in 1 25; do
    simulate macos-bash32-race STUB_FROM="$from" STUB_RC=1 STUB_TAP='1..1
not ok 1 race'
    [ "$status" -eq 1 ]
    [[ "$output" == *"failed on run $from/25"* ]] || false
    simulate macos-bash32-race STUB_FROM="$from" STUB_TAP='1..1
ok 1 race # skip no tool'
    [ "$status" -eq 1 ]
    [[ "$output" == *"must not skip"*"run $from/25"* ]] || false
    simulate macos-bash32-race STUB_FROM="$from" STUB_TAP='1..0'
    [ "$status" -eq 1 ]
    [[ "$output" == *"zero tests executed on run $from/25"* ]] || false
  done
  # A crash without a "not ok" line, and a "not ok" with a good exit code.
  simulate macos-bash32-race STUB_RC=1 STUB_TAP='1..1'
  [ "$status" -eq 1 ]
  simulate macos-bash32-race STUB_TAP='1..1
not ok 1 race'
  [ "$status" -eq 1 ]
}

@test "race: refuses to start when flock is there or the number of runs is wrong" {
  simulate macos-bash32-race STUB_FLOCK=1
  echo "$output"
  [ "$status" -eq 1 ]
  [[ "$output" == *"flock is unexpectedly available"* ]] || false
  [[ "$output" != *"CALL"* ]] || false
  local bad
  for bad in "" 0 many; do
    job macos-bash32-race | jq -r '.steps[-1].run' > "$TEST_TMP/race.sh"
    run env RACE_RUNS="$bad" RACE_PART=1 bash -e "$TEST_TMP/race.sh"
    [ "$status" -ne 0 ]
    [[ "$output" == *"RACE_RUNS"* ]] || false
  done
}

@test "suites: the lock tests without flock run before flock is installed" {
  local steps
  steps="$(job macos-bash32-suites | jq -r '.steps | to_entries[] | select(.value.run != null)
    | if (.value.run | contains("brew install util-linux")) then "install"
      elif (.value.run | contains("two-reaper serialisation")) then "fallback"
      elif (.value.run | contains("flock identity check yields VERIFIED")) then "identity" else empty end')"
  [ "$steps" = "fallback
install
identity" ]
  [ "$(job macos-bash32-race | grep -c 'util-linux')" -eq 0 ]
  simulate macos-bash32-suites STUB_FLOCK=1
  [ "$status" -eq 1 ]
  [[ "$output" == *"flock is unexpectedly available"* ]] || false
}
