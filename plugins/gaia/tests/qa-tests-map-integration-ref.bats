#!/usr/bin/env bats
# qa-tests-map-integration-ref.bats — test-to-AC map entries that name a test
# file at a commit of the integration branch.
#
# A story merged before the guard for one of its criteria existed has no such
# test file in its own tree. Its map entry may name the file at a full commit
# of the integration branch; the entry counts only with a recorded run of the
# guard, with exit code 0, over the story's own change.

load 'test_helper.bash'

setup() {
  common_setup
  KEY="E$((900))-S$((78))"
  ANALYZER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/ac-coverage-analyzer.sh"
  COLLECTOR="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/phase3a-collect.sh"
  RECORDER="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/scripts/record-guard-run.sh"
  RESOLVER="$SCRIPTS_DIR/verdict-resolver.sh"
  [ -x "$ANALYZER" ] || { echo "missing script under test: $ANALYZER" >&2; return 1; }
  [ -x "$RECORDER" ] || { echo "missing script under test: $RECORDER" >&2; return 1; }

  ROOT="$TEST_TMP/project"
  FOLDER="$ROOT/artifacts/my-story"
  STORY="$FOLDER/story.md"
  MAP="$FOLDER/test-ac-map.json"
  RECORD="$FOLDER/guard-runs.json"
  REPO="$ROOT/repo"
  TREE="$ROOT/tree"
  OUT="$TEST_TMP/out"
  CHECK="$TEST_TMP/check.json"
  GUARD_TEST="tests/guard.bats"
  GUARD_NAME="the guard reports a forbidden word"
  mkdir -p "$ROOT/.gaia/config" "$FOLDER" "$OUT"

  # The promotion chain is read from this project only.
  unset PROJECT_CONFIG PROJECT_PATH
  export PROJECT_ROOT="$ROOT" CLAUDE_PROJECT_ROOT="$ROOT"
  write_config trunk
  printf '{"findings":[]}\n' > "$TEST_TMP/llm.json"
  write_story
  build_repo
}
teardown() { common_teardown; }

# --- helpers ---

write_config() {
  cat > "$ROOT/.gaia/config/project-config.yaml" <<CFG
ci_cd:
  promotion_chain:
    - id: first
      branch: $1
    - id: second
      branch: release
CFG
}

write_story() {
  cat > "$STORY" <<STORY
---
key: "$KEY"
title: "Test story"
status: review
priority: "P1"
---

# Story

## Acceptance Criteria

- [x] **AC1:** Given the changed files, when they are scanned, then no forbidden word is present.
STORY
}

g() { git -C "$REPO" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

commit_all() {
  g add -A
  g commit -q -m "$1"
  g rev-parse HEAD
}

# bats_test <name> — one test block; the keyword is split so that bats does
# not count it as a test of this file.
bats_test() { printf '@%s "%s" { true; }\n' "test" "$1"; }

# Integration branch "trunk": START, then the merged story commit STORY_SHA,
# then the guard commit GUARD_SHA. TREE is a checkout of STORY_SHA.
build_repo() {
  git init -q "$REPO"
  g symbolic-ref HEAD refs/heads/trunk
  mkdir -p "$REPO/tests" "$REPO/src"
  bats_test "login works" > "$REPO/tests/login.bats"
  printf 'one\n' > "$REPO/src/a.txt"
  START_SHA="$(commit_all start)"
  printf 'two\n' >> "$REPO/src/a.txt"
  STORY_SHA="$(commit_all story)"
  mkdir -p "$REPO/bin"
  write_guard
  bats_test "$GUARD_NAME" > "$REPO/$GUARD_TEST"
  GUARD_SHA="$(commit_all guard)"
  git -C "$REPO" worktree add -q --detach "$TREE" "$STORY_SHA"
}

# The guard reads only the lines added between two commits, and takes its
# pattern from a file next to it, so it works only when extracted as a whole.
write_guard() {
  printf 'forbidden\n' > "$REPO/bin/pattern"
  cat > "$REPO/bin/guard.sh" <<'GUARD'
#!/usr/bin/env bash
here="$(cd "$(dirname "$0")" && pwd)"
if git -C "$1" diff "$2" "$3" | grep '^+' | grep -q -f "$here/pattern"; then
  echo "forbidden word added"
  exit 1
fi
echo "clean: $2..$3"
GUARD
  chmod +x "$REPO/bin/guard.sh"
}

# write_ref_map <file> <test> <ref> — one entry for AC1.
write_ref_map() {
  jq -n --arg f "$1" --arg t "$2" --arg r "$3" \
    '{entries: [{ac: "AC1", file: $f, test: $t, ref: $r}]}' > "$MAP"
}

guard_entry() { write_ref_map "$GUARD_TEST" "$GUARD_NAME" "$GUARD_SHA"; }

# record [option value]... — run the guard over the story commit and record it.
record() {
  "$RECORDER" --story-file "$STORY" --repo "$TREE" --test-file "$GUARD_TEST" \
    --ref "$GUARD_SHA" --base "$START_SHA" --head "$STORY_SHA" "$@" \
    -- bin/guard.sh '{repo}' '{base}' '{head}'
}

# edit_record <jq filter> — change the record after it was written.
edit_record() {
  jq "$1" "$RECORD" > "$RECORD.new"
  mv "$RECORD.new" "$RECORD"
}

analyze() {
  "$ANALYZER" --story-file "$STORY" --story-key "$KEY" \
    --test-dir "${1:-$TREE}" --stack "${2:-bash-dev}" > "$CHECK"
}

covered() {
  jq -e '.status == "passed" and .findings == []
    and .ac_results == [{ac_id: "AC1", matched: true, test_count: 1, status: "MET"}]' "$CHECK"
}

# refused <text> — one blocking critical map finding holds the text, and the
# criterion is not counted.
refused() {
  jq -e --arg want "$1" '.status == "failed"
    and .ac_results[0].status == "NOT MET" and .ac_results[0].test_count == 0
    and (has("integration_branch_tests") | not)
    and ([.findings[] | select(.rule == "ac-coverage-map")]
      | length == 1 and .[0].blocking == true and .[0].severity == "critical"
        and (.[0].message | contains($want)))' "$CHECK" || { cat "$CHECK" >&2; return 1; }
}

verdict_is() {
  "$COLLECTOR" --story-key "$KEY" --story-file "$STORY" \
    --output-dir "$OUT" --test-dir "$TREE" --stack bash-dev
  run "$RESOLVER" --analysis-results "$OUT/analysis-results.json" \
    --llm-findings "$TEST_TMP/llm.json"
  [ "$status" -eq 0 ]
  [ "${lines[${#lines[@]}-1]}" = "$1" ]
}

# state_of <dir> — HEAD, branch, changes and refs of a work tree.
state_of() {
  git -C "$1" rev-parse HEAD
  git -C "$1" symbolic-ref -q HEAD || echo detached
  git -C "$1" status --porcelain --untracked-files=all
  git -C "$1" for-each-ref
  git -C "$1" worktree list
}

# --- entries that count ---

@test "ref entry: a recorded guard run lets a test of the integration branch cover a criterion" {
  guard_entry
  record
  before="$(state_of "$TREE")"
  analyze
  covered
  jq -e --arg ref "$GUARD_SHA" --arg f "$GUARD_TEST" --arg t "$GUARD_NAME" \
    --arg base "$START_SHA" --arg head "$STORY_SHA" \
    '.integration_branch_tests | length == 1 and (.[0]
      | .ac == "AC1" and .file == $f and .test == $t
        and .source == "integration-branch" and .branch == "trunk" and .ref == $ref
        and .guard_run.base == $base and .guard_run.head == $head
        and .guard_run.exit_code == 0
        and .guard_run.command == ["bin/guard.sh", "{repo}", "{base}", "{head}"])' "$CHECK"
  [ "$before" = "$(state_of "$TREE")" ]
  verdict_is APPROVE
}

@test "ref entry: the remote integration branch decides when there is one" {
  git clone -q "$REPO" "$ROOT/clone"
  git -C "$ROOT/clone" checkout -q --detach "$STORY_SHA"
  guard_entry
  record
  analyze "$ROOT/clone"
  covered
  # A commit that is only on the local branch of that name was never merged.
  git -C "$ROOT/clone" update-ref refs/remotes/origin/trunk "$STORY_SHA"
  analyze "$ROOT/clone"
  refused "not on the integration branch trunk"
}

@test "ref entry: the recorded base of the review round is accepted" {
  g checkout -q -b topic "$STORY_SHA"
  printf 'three\n' >> "$REPO/src/a.txt"
  commit_all more > /dev/null
  printf 'four\n' >> "$REPO/src/a.txt"
  last="$(commit_all last)"
  git -C "$TREE" checkout -q --detach "$last"
  guard_entry
  record --base "$START_SHA" --head "$last"
  analyze
  refused "(base)"
  packet() { printf '# Review Packet\n\nround: %s\nbase_sha: %s\nhead_sha: %s\n\n## Diff\n\nbase_sha: %s\n' "$1" "$2" "$3" "$STORY_SHA" > "$FOLDER/review-packet-$1.md"; }
  packet 2 "$START_SHA" "$last"
  analyze
  covered
  # Only the latest round of this commit has a say; numbers are not sorted as text.
  packet 10 "$STORY_SHA" "$last"
  analyze
  refused "(base)"
}

@test "ref entry: the first parent is a base only for a commit on the integration branch" {
  guard_entry
  # A squash-merged story: its first parent is the branch before the story.
  record
  analyze
  covered
  # A story of two commits that is not merged: the first parent of the last
  # commit leaves the first commit out, so that run proves nothing.
  g checkout -q -b topic "$START_SHA"
  printf 'three\n' > "$REPO/src/b.txt"
  first="$(commit_all first)"
  printf 'four\n' >> "$REPO/src/b.txt"
  last="$(commit_all last)"
  git -C "$TREE" checkout -q --detach "$last"
  record --base "$first" --head "$last"
  analyze
  refused "(base)"
  # The same commits merged with a merge commit: its first parent is the
  # branch before the story, and the run covers both commits.
  g checkout -q trunk
  g merge -q --no-ff -m merge topic
  merged="$(g rev-parse HEAD)"
  git -C "$TREE" checkout -q --detach "$merged"
  record --base "$GUARD_SHA" --head "$merged"
  analyze
  covered
}

@test "ref entry: the same test found in the tree and named at a commit counts once" {
  jq -n --arg r "$START_SHA" '{entries: [
    {ac: "AC1", file: "tests/login.bats", test: "login works"},
    {ac: "AC1", file: "tests/login.bats", test: "login works", ref: $r}]}' > "$MAP"
  "$RECORDER" --story-file "$STORY" --repo "$TREE" --test-file tests/login.bats \
    --ref "$GUARD_SHA" --base "$START_SHA" --head "$STORY_SHA" \
    -- bin/guard.sh '{repo}' '{base}' '{head}'
  jq --arg r "$GUARD_SHA" '.entries[1].ref = $r' "$MAP" > "$MAP.new" && mv "$MAP.new" "$MAP"
  analyze
  covered
}

@test "ref entry: every stack's file patterns decide at a commit as in the tree" {
  # <stack> <matching file> <other file> <line that defines the test t>
  while IFS='|' read -r stack good bad name line; do
    mkdir -p "$(dirname "$REPO/$good")" "$(dirname "$REPO/$bad")"
    printf '%s\n' "$line" > "$REPO/$good"
    printf '%s\n' "$line" > "$REPO/$bad"
    ref="$(commit_all "$stack")"
    git -C "$TREE" checkout -q --detach "$STORY_SHA"
    for file in "$good" "$bad"; do
      rm -f "$RECORD"
      write_ref_map "$file" "$name" "$ref"
      record --test-file "$file" --ref "$ref"
      analyze "$TREE" "$stack"
      if [ "$file" = "$good" ]; then
        covered || { echo "$stack $file" >&2; return 1; }
      else
        refused "not a test file" || { echo "$stack $file" >&2; return 1; }
      fi
      # Discovery in a tree that holds the file gives the same answer.
      jq 'del(.entries[].ref)' "$MAP" > "$MAP.new" && mv "$MAP.new" "$MAP"
      analyze "$REPO" "$stack"
      want=MET; [ "$file" = "$good" ] || want="NOT MET"
      [ "$(jq -r '.ac_results[0].status' "$CHECK")" = "$want" ] || { echo "$stack $file in tree" >&2; return 1; }
    done
  done <<'STACKS'
ts-dev|web/a.spec.tsx|web/a.tsx|shows it|it('shows it', f)
ts-dev|web/__tests__/b.js|web/__tests__/b.css|shows it|it('shows it', f)
angular-dev|ng/a.spec.ts|ng/a.spec.tsx|shows it|it('shows it', f)
java-dev|m/src/test/x/ATest.java|m/src/main/ATest.java|testIt|public void testIt() {}
python-dev|py/test_a.py|py/a.py|test_it|def test_it():
go-dev|go/a_test.go|go/a.go|TestIt|func TestIt(t *testing.T) {}
flutter-dev|app/test/a_test.dart|app/lib/a_test.dart|shows it|test('shows it', f)
mobile-dev|ios/ATests.swift|ios/A.swift|testIt|func testIt() {}
mobile-dev|and/ATest.kt|and/A.kt|testIt|fun testIt() {}
bash-dev|sh/a.bats|sh/a.sh|shows it|@test "shows it" {
embedded-dev|c/a_test.c|c/a.c|test_it|void test_it(void) {}
STACKS
}

# --- the guard-run record ---

@test "record: a run is written with its command, commits, exit code, output hash and time" {
  before="$(state_of "$TREE")"
  run record
  [ "$status" -eq 0 ]
  [ "$before" = "$(state_of "$TREE")" ]
  [ -z "$(ls -A "$TMPDIR" 2>/dev/null | grep guard-run || true)" ]
  hash="$(printf 'clean: %s..%s\n' "$START_SHA" "$STORY_SHA" | { shasum -a 256 2>/dev/null || sha256sum; } | cut -d' ' -f1)"
  jq -e --arg f "$GUARD_TEST" --arg ref "$GUARD_SHA" --arg base "$START_SHA" \
    --arg head "$STORY_SHA" --arg hash "$hash" \
    '.schema_version == 1 and (.runs | length == 1) and (.runs[0]
      | .test_file == $f and .ref == $ref and .base == $base and .head == $head
        and .command == ["bin/guard.sh", "{repo}", "{base}", "{head}"]
        and .exit_code == 0 and .output_sha256 == $hash
        and (.recorded_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$")))' "$RECORD"
}

@test "record: a failing guard keeps its exit code and the entry is refused" {
  printf 'forbidden\n' >> "$REPO/src/a.txt"
  bad="$(commit_all bad)"
  git -C "$TREE" checkout -q --detach "$bad"
  guard_entry
  run record --base "$GUARD_SHA" --head "$bad"
  [ "$status" -eq 1 ]
  jq -e '.runs[0].exit_code == 1' "$RECORD"
  analyze
  refused "(exit_code)"
  verdict_is REQUEST_CHANGES
}

@test "record: runs are added in order and the latest one for the commit counts" {
  guard_entry
  record
  record
  jq -e '.runs | length == 2' "$RECORD"
  analyze
  covered
  edit_record '.runs[1].exit_code = 3'
  analyze
  refused "(exit_code)"
}

@test "record: a guard that changes the work tree is not recorded" {
  g checkout -q trunk
  printf '#!/usr/bin/env bash\necho x > "$1/new-file"\n' > "$REPO/bin/guard.sh"
  ref="$(commit_all writer)"
  run record --ref "$ref"
  [ "$status" -eq 2 ]
  [[ "$output" == *"changed the work tree"* ]]
  [ ! -e "$RECORD" ]
}

@test "record: input that cannot prove anything is refused and nothing is written" {
  # refuses <text> <recorder argument>...
  refuses() {
    local want="$1"; shift
    run "$RECORDER" "$@"
    [ "$status" -eq 2 ] || { echo "status $status: $output" >&2; return 1; }
    [[ "$output" == *"$want"* ]] || { echo "$output" >&2; return 1; }
    [ ! -e "$RECORD" ]
  }
  common=(--story-file "$STORY" --repo "$TREE" --test-file "$GUARD_TEST")
  range=(--base "$START_SHA" --head "$STORY_SHA")
  cmd=(-- bin/guard.sh '{repo}' '{base}' '{head}')
  refuses "full 40-character" "${common[@]}" "${range[@]}" --ref "${GUARD_SHA:0:12}" "${cmd[@]}"
  refuses "not a commit" "${common[@]}" "${range[@]}" --ref "$(printf '%040d' 7)" "${cmd[@]}"
  refuses "same commit" "${common[@]}" --ref "$GUARD_SHA" --base "$STORY_SHA" --head "$STORY_SHA" "${cmd[@]}"
  refuses "{base}" "${common[@]}" "${range[@]}" --ref "$GUARD_SHA" -- bin/guard.sh '{repo}' '{head}'
  refuses "is not a file at" "${common[@]}" "${range[@]}" --ref "$STORY_SHA" "${cmd[@]}"
  refuses "is not a file at" "${common[@]}" "${range[@]}" --ref "$GUARD_SHA" -- bin/none.sh '{base}' '{head}'
  refuses "named story.md" --story-file "$ROOT/other.md" --repo "$TREE" --test-file "$GUARD_TEST" "${range[@]}" --ref "$GUARD_SHA" "${cmd[@]}"
  refuses "no guard command" "${common[@]}" "${range[@]}" --ref "$GUARD_SHA"
}

@test "record: a file in another format is kept as it is" {
  printf '{"runs":"none"}\n' > "$RECORD"
  run record
  [ "$status" -eq 2 ]
  [[ "$output" == *"it is left as it is"* ]]
  [ "$(cat "$RECORD")" = '{"runs":"none"}' ]
}

@test "ref entry: without a guard run, or with one that does not match, it is refused" {
  guard_entry
  analyze
  refused "guard-runs.json is missing"
  record
  cp "$RECORD" "$TEST_TMP/good.json"
  zeros="$(printf '%040d' 0)"
  while IFS='|' read -r change want; do
    cp "$TEST_TMP/good.json" "$RECORD"
    edit_record "$change"
    analyze
    refused "$want" || { echo "$change" >&2; return 1; }
  done <<CASES
.runs[0].test_file = "tests/login.bats"|(test_file)
.runs[0].ref = "$STORY_SHA"|(ref)
.runs[0].head = "$GUARD_SHA"|(head)
.runs[0].base = "$zeros"|(base)
.runs[0].base = "$STORY_SHA"|(base)
.runs[0].command[0] = "bin/none.sh"|(command)
.runs = []|(test_file)
CASES
}

@test "ref entry: a record that is not in the format of the record script is refused" {
  guard_entry
  record
  cp "$RECORD" "$TEST_TMP/good.json"
  while IFS='|' read -r change want; do
    cp "$TEST_TMP/good.json" "$RECORD"
    edit_record "$change"
    analyze
    refused "$want" || { echo "$change" >&2; return 1; }
  done <<'CASES'
.schema_version = 2|schema_version
.note = "by hand"|unknown field note
.runs = {}|runs
.runs[0] = "ok"|run 1 is not an object
del(.runs[0].test_file)|test_file
del(.runs[0].command)|command
.runs[0].command = ["bin/guard.sh"]|command
.runs[0].ref = "abc"|ref
.runs[0].base = 1|base
.runs[0].head = "HEAD"|head
del(.runs[0].exit_code)|exit_code
.runs[0].exit_code = "0"|exit_code
.runs[0].exit_code = false|exit_code
del(.runs[0].output_sha256)|output_sha256
.runs[0].recorded_at = "today"|recorded_at
.runs[0].by = "hand"|unknown field by
CASES
  printf 'not json\n' > "$RECORD"
  analyze
  refused "guard-runs.json is not valid JSON"
  printf '' > "$RECORD"
  analyze
  refused "guard-runs.json"
  rm "$RECORD"
  ln -s "$TEST_TMP/nowhere" "$RECORD"
  analyze
  refused "guard-runs.json"
}

# --- refs that cannot be used ---

@test "ref entry: a ref that is not a full commit of the integration branch is refused" {
  record
  g checkout -q --detach "$GUARD_SHA"
  printf 'x\n' > "$REPO/src/side.txt"
  side="$(commit_all side)"
  g tag -a -m tag marked "$GUARD_SHA"
  tag_id="$(g rev-parse refs/tags/marked)"
  upper="$(printf '%s' "$GUARD_SHA" | tr 'abcdef' 'ABCDEF')"
  while IFS='|' read -r ref want; do
    write_ref_map "$GUARD_TEST" "$GUARD_NAME" "$ref"
    analyze
    refused "$want" || { echo "$ref" >&2; return 1; }
  done <<CASES
$(printf '%040d' 7)|is not a commit of the repository
$tag_id|is not a commit of the repository
$side|not on the integration branch trunk
${GUARD_SHA:0:12}|full 40-character
trunk|full 40-character
${upper}|full 40-character
|full 40-character
CASES
  # A ref of another type is still a ref: the entry never counts as one without.
  for value in null 7 '[]' '{}'; do
    jq -n --argjson r "$value" '{entries: [{ac: "AC1", file: "tests/login.bats", test: "login works", ref: $r}]}' > "$MAP"
    analyze
    refused "full 40-character"
  done
}

@test "ref entry: a file or test that is missing at the ref is refused" {
  record
  while IFS='|' read -r file name want; do
    write_ref_map "$file" "$name" "$GUARD_SHA"
    analyze
    refused "$want" || { echo "$file $name" >&2; return 1; }
  done <<CASES
tests/none.bats|$GUARD_NAME|the file does not exist at that commit
./$GUARD_TEST|$GUARD_NAME|the file does not exist at that commit
tests|$GUARD_NAME|the file does not exist at that commit
$GUARD_TEST|the guard reports|the file has no test with that name at that commit
bin/guard.sh|$GUARD_NAME|not a test file
CASES
  # The file exists now, but not yet at the commit the entry names.
  write_ref_map "$GUARD_TEST" "$GUARD_NAME" "$STORY_SHA"
  analyze
  refused "the file does not exist at that commit"
  jq -n --arg f "$GUARD_TEST" --arg t "$GUARD_NAME" --arg r "$GUARD_SHA" \
    '{entries: [{ac: "AC1", file: $f, test: ("none\n" + $t), ref: $r}]}' > "$MAP"
  analyze
  refused "control character"
}

@test "ref entry: a file whose tests cannot be read at the ref is refused" {
  guard_entry
  record
  # grep fails only on the file of the entry, which is not in the tree.
  REAL_GREP="$(command -v grep)"
  export REAL_GREP GUARD_NAME
  mkdir "$TEST_TMP/stubs"
  cat > "$TEST_TMP/stubs/grep" <<'STUB'
#!/usr/bin/env bash
[ "$1" = -oE ] || exec "$REAL_GREP" "$@"
input="$(cat)"
case "$input" in *"$GUARD_NAME"*) exit 2 ;; esac
printf '%s\n' "$input" | "$REAL_GREP" "$@"
STUB
  chmod +x "$TEST_TMP/stubs/grep"
  PATH="$TEST_TMP/stubs:$PATH" analyze
  refused "the test names of the file cannot be read at that commit"
}

@test "ref entry: a file with a NUL byte at the ref is refused" {
  # The byte comes long after the named test, so that test can still be found.
  { bats_test "$GUARD_NAME"
    awk 'BEGIN { for (i = 0; i < 3000; i++) print "# this line declares nothing at all" }'
    printf '\0\n'; } > "$REPO/$GUARD_TEST"
  GUARD_SHA="$(commit_all "guard with a NUL byte")"
  guard_entry
  record
  analyze
  refused "the file holds a NUL byte at that commit"
}

@test "ref entry: an unknown criterion, no promotion chain or no repository is refused" {
  guard_entry
  record
  rm "$ROOT/.gaia/config/project-config.yaml"
  analyze
  refused "the integration branch could not be read"
  write_config absent
  analyze
  refused "the integration branch absent does not exist"
  write_config trunk
  mkdir "$TEST_TMP/plain"
  analyze "$TEST_TMP/plain"
  refused "not in a git repository"
  jq '.entries += [.entries[0] | .ac = "AC9"]' "$MAP" > "$MAP.new" && mv "$MAP.new" "$MAP"
  analyze
  jq -e '.status == "failed" and .ac_results[0].status == "MET"
    and ([.findings[] | select(.blocking)] | length == 1
      and (.[0].message | contains("AC9") and contains("no such AC")))' "$CHECK"
}

# --- entries without a ref ---

@test "without a ref only a file of the reviewed tree counts, whatever is recorded" {
  guard_entry
  record
  jq 'del(.entries[].ref)' "$MAP" > "$MAP.new" && mv "$MAP.new" "$MAP"
  analyze
  refused "the file is not a discovered test file"
  jq -n '{entries: [{ac: "AC1", file: "tests/login.bats", test: "login works"}]}' > "$MAP"
  analyze
  covered
  jq -e 'keys == ["ac_results", "findings", "name", "status", "unattributed_tests"]' "$CHECK"
}

@test "a ref entry does not add the files of its commit to test discovery" {
  guard_entry
  record
  analyze
  jq -e '.unattributed_tests == [{file: "tests/login.bats", identifier: "login works"}]' "$CHECK"
}

# --- documentation ---

@test "the skill, the command page and the changelog describe the ref and the guard run" {
  page="$BATS_TEST_DIRNAME/../../../documentation/commands/gaia-review-qa.html"
  skill="$BATS_TEST_DIRNAME/../skills/gaia-qa-tests/SKILL.md"
  for file in "$page" "$skill"; do
    grep -q 'record-guard-run.sh' "$file"
    grep -q 'guard-runs.json' "$file"
    grep -q 'merged before' "$file"
    grep -Eq '"ref"' "$file"
  done
  # The record is not proof by itself: the reviewer runs the guard again.
  grep -q 'Run the recorded guard again' "$skill"
  grep -q 'guard run' "$BATS_TEST_DIRNAME/../CHANGELOG.md"
}
