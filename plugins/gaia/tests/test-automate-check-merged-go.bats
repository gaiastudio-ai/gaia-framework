#!/usr/bin/env bats
# test-automate-check-merged-go.bats
#
# /gaia-test-automate --check-merged with listed Go tests, run with the real go
# command, and with stories checked before and after their merge. The other tests
# of the mode are in test-automate-check-merged.bats, what both share is in
# test-automate-check-merged.bash.
#
# A missing script or a missing go fails these tests. No test here is skipped.
#
# Tested scripts: skills/gaia-test-automate/scripts/subcmd-check-merged.sh,
# scripts/review-common/qa-test-runner.sh and scripts/review-gate.sh.

load 'test_helper.bash'
load 'test-automate-check-merged.bash'

@test "check-merged: control characters reach neither terminal nor report nor evidence" {
  _go_project
  local esc=$'\033' name
  _go_file api/calc/plain_test.go - 'TestPlain|t.Run("x \x1b[31m y", func(t *testing.T) { t.Fatal("red") })' \
    'TestSkips|t.Skip("off \x1b]0;PWNED\x07 \x1b[2J \u009b2J")'
  _commit control
  _story '- `api/calc/plain_test.go`'
  _plain_outputs() {
    jq -e . "$(_evidence)" > /dev/null
    [ "$(cat "$(_report)" "$(_evidence)" - <<<"$output" | LC_ALL=C tr -d '\011\012\040-\176\200-\377' | wc -c | tr -d ' ')" = 0 ]
    ! cat "$(_report)" "$(_evidence)" - <<<"$output" | LC_ALL=C grep -q "$(printf '\302\233')" || return 1
    ! jq -r '.. | strings' "$(_evidence)" | LC_ALL=C grep -q "$esc" || return 1
  }
  _check
  _exit_is 2
  _plain_outputs
  grep -F 'TestPlain/x_' "$(_report)" | _has 'not ok'
  # File names: one that runs, and one that is refused.
  name="tests/a${esc}cb.bats"
  mv "$TREE/tests/listed.bats" "$TREE/$name"
  _commit name
  _story "- \`$name\`"
  _check
  _exit_is 0
  _plain_outputs
  printf '%s\n' "@test \"red ${esc}c name\" {" false '}' > "$TREE/tests/red.bats"
  _commit red
  _story '- `tests/red.bats`'
  _check
  _exit_is 2
  grep -qF 'not ok 1 red' "$(_report)"
  _plain_outputs
  _story "- \`tests/gone${esc}c.bats\`"
  _check
  _exit_is 3
  _plain_outputs
  _story '- `api/calc/plain_test.go`' "- \`api/gone${esc}c_test.go\`"
  _check
  _exit_is 3
  _plain_outputs
}

# _go_command <command of tier 1> [command of tier 2]
_go_command() {
  { printf 'project_path: tree\ntest_execution:\n'
    printf '  tier_1:\n    placement: local\n    command: "%s"\n    timeout_seconds: 120\n' "$1"
    [ -z "${2:-}" ] || printf '  tier_2:\n    placement: ci-pre-merge\n    command: "%s"\n    timeout_seconds: 900\n' "$2"
  } > "$CONFIG"
}

@test "runner: every form of go test that is followed, and the ones that are refused" {
  _go_project
  _go_file api/calc/strict_test.go '//go:build !integration' 'TestStrict|'
  _commit forms
  mkdir -p "$TREE/tools"
  local command
  for command in 'go test ./...' 'cd api && go vet ./... && go test -race --short -run=TestA -timeout 5m ./calc' 'cd api/calc && go test' \
    'cd tools && go test ./... && cd ../api && go test ./...' 'cd api && go build ./... && go test -count=1 -v ./calc -args -deep'; do
    _go_command "$command"
    _pick api/calc/plain_test.go
    _exit_is 0 || { echo "$command"; return 1; }
    [[ "$output" == $'go\tapi\t120\t'* ]] || return 1
  done
  for command in 'STRICT=s3cret go test ./...' 'CI=true go test ./...' 'GOFLAGS=-s3cret go test ./...' 'env STRICT=s3cret go test ./...' \
    'export STRICT=s3cret; go test ./...' 'go test ./... | tee s3cret' "go test -run 'A|s3cret' ./..." 'go test -tags="a s3cret" ./...' \
    'go test -s3cret ./...' 'go test -tags' 'go test -tags=a -tags=b ./...' 'go env -w GOFLAGS=-s3cret && go test ./...' 'go run ./s3cret && go test ./...' \
    'make s3cret && go test ./...' 'gotestsum -- s3cret && go test ./...' '/usr/bin/go test ./...' 'go test ./s3cret/*' 'cd tools && go test ./...' \
    'go test ./... && go test -tags=integration ./...'; do
    C="$command" awk 'BEGIN { print "test_execution:\n  tier_1:\n    placement: local\n    command: " ENVIRON["C"] }' > "$CONFIG"
    # The last one runs a file for both builds twice.
    _pick api/calc/plain_test.go
    { [ "$status" -eq 3 ] && [[ "$output" == *'cannot follow the test command of test_execution.tier_1.command'* && "$output" != *s3cret* ]]; } \
      || { printf 'followed: %s\n%s\n' "$command" "$output"; return 1; }
  done
  _go_command 'CI=true go test ./...'
  _pick api/calc/plain_test.go
  [[ "$output" == *'(CI) in front of go test'* ]] || return 1
  printf '{"scripts":{"go":"go test ./..."}}\n' > "$TREE/package.json"
  _go_command 'CI=true npm run go'
  _pick api/calc/plain_test.go
  [[ "$output" == *'(CI) in front of go test'* ]] || return 1
  _go_command 'npm run go'
  _pick api/calc/plain_test.go
  _exit_is 0
  # Each of the two files fits one of the calls only.
  _go_command 'go test ./... && go test -tags=integration ./...'
  _pick api/calc/strict_test.go
  _exit_is 0
  _pick api/calc/store_test.go
  _exit_is 0
}

@test "runner: go test counts for a file only when its packages surely hold it" {
  _go_project
  _go_module api/inner
  _go_file api/inner/deep/deep_test.go - 'TestDeep|'
  _go_file api/calc/testdata/x/data_test.go - 'TestData|'
  _go_file api/_old/old_test.go - 'TestOld|'
  mkdir -p "$TREE/other"
  _commit packages
  local file command
  while IFS='|' read -r file command; do
    _go_command "$command"
    _pick "$file"
    _exit_is 0 || { echo "refused: $file, $command"; return 1; }
  done <<'LIST'
api/calc/plain_test.go|go test ./...
api/calc/plain_test.go|go test ./api/...
api/calc/plain_test.go|go test ./api/calc
api/calc/plain_test.go|cd api && go test ./other ./calc/
api/calc/plain_test.go|cd api && go test ../api/...
api/calc/plain_test.go|cd api/calc && go test
api/calc/plain_test.go|cd api/calc && go test -v .
api/calc/plain_test.go|cd api && go test -count 1 -run TestPlain -vet off -timeout 5m ./calc -v
api/calc/plain_test.go|go test ./other/... && go test ./api/...
api/inner/deep/deep_test.go|cd api/inner && go test ./...
api/_old/old_test.go|cd api && go test ./_old
LIST
  while IFS='|' read -r file command; do
    _go_command "$command"
    _pick "$file"
    { [ "$status" -eq 3 ] && [[ "$output" == *"listed test $file: this check cannot follow the test command of test_execution.tier_1.command: it "*' packages '*'UNVERIFIED'* && "$output" != *s3cret* ]]; } \
      || { printf 'followed: %s, %s\n%s\n' "$file" "$command" "$output"; return 1; }
  done <<'LIST'
api/calc/plain_test.go|go test ./other/...
api/calc/plain_test.go|go test ./s3cret
api/calc/plain_test.go|cd other && go test ../api/...
api/calc/plain_test.go|go test ./api
api/calc/plain_test.go|cd api && go test
api/calc/plain_test.go|cd api && go test -v -count 1
api/calc/plain_test.go|cd api && go test ./cal/...
api/calc/plain_test.go|cd api && go test ./c...
api/calc/plain_test.go|cd api && go test ...
api/calc/plain_test.go|cd api && go test example.com/api/calc
api/calc/plain_test.go|cd api && go test example.com/s3cret/... && go test ./...
api/calc/plain_test.go|cd api && go test ./calc/plain_test.go
api/calc/plain_test.go|cd api && go test -run ./calc
api/calc/plain_test.go|cd api && go test ./other -args ./calc
api/inner/deep/deep_test.go|cd api && go test ./...
api/_old/old_test.go|cd api && go test ./...
LIST
  # The start folder has a module of its own, so go does not reach the other one.
  printf 'module example.com/top\n\ngo 1.21\n' > "$TREE/go.mod"
  _go_command 'go test ./api/...'
  _pick api/calc/plain_test.go
  _exit_is 3
  [[ "$output" == *'packages that do not hold the file'* ]] || return 1
  # With a go.work it does.
  printf 'go 1.21\n\nuse (\n\t.\n\t./api\n\t./api/inner\n)\n' > "$TREE/go.work"
  _pick api/calc/plain_test.go
  _exit_is 0
  # But "/..." of one module still does not reach into the next one.
  _pick api/inner/deep/deep_test.go
  _exit_is 3
  rm "$TREE/go.work" "$TREE/go.mod"
  # A folder that go.mod leaves out is not certain, a single package is.
  cp "$TREE/api/go.mod" "$TEST_TMP/go.mod"
  printf '\nignore ./calc\n' >> "$TREE/api/go.mod"
  _go_command 'cd api && go test ./...'
  _pick api/calc/plain_test.go
  _exit_is 3
  [[ "$output" == *'does not surely hold this file'* ]] || return 1
  cp "$TEST_TMP/go.mod" "$TREE/api/go.mod"
  # Another folder by option, and words that go hands on to the test.
  for command in 'go test -C api ./...' 'cd api && go test ./other -v ./calc'; do
    _go_command "$command"
    _pick api/calc/plain_test.go
    _exit_is 3
    [[ "$output" == *'an option that this check does not know'* ]] || return 1
  done
  # A tier whose packages hold the file is used when the first one leaves it out.
  _go_command 'go test ./other/...' 'cd api && go test ./calc'
  _pick api/calc/plain_test.go
  _exit_is 0
  [[ "$output" == *$'\ttest_execution.tier_2.command' ]] || return 1
  # No tier takes the place of a stack whose packages leave the file out.
  _go_command 'cd api && go test ./...'
  printf 'stacks: [{name: svc, language: go, paths: ["api/**"], test_cmd: "cd api && go test ./other/..."}]\n' >> "$CONFIG"
  _pick api/calc/plain_test.go
  _exit_is 3
  [[ "$output" == *'test command of stack svc: it runs go test for packages that do not hold the file'* ]] || return 1
  [[ "$output" == *"One test_cmd may join several folders with &&, for example 'cd apps/a && go test ./... && cd ../b && go test ./...'"* ]] || return 1
}

@test "check-merged: the go command of a stack counts when its paths stand on one line" {
  _go_project
  _go_file api/calc/main_test.go '//go:build integration' '=func TestMain(m *testing.M) { println("not set up"); os.Exit(1) }'
  _commit main
  _story '- `api/calc/plain_test.go`'
  _go_command 'go test ./...'
  _check
  _exit_is 0
  printf 'stacks: [{name: svc, language: go, paths: ["api/**"], test_cmd: "go test -tags=integration ./..."}]\n' >> "$CONFIG"
  _check
  [ "$status" -ne 0 ]
  _gate PASSED
  [ "$status" -ne 0 ]
}

@test "check-merged: the build tags of the go command choose the other files of the package too" {
  _go_project
  printf '//go:build !strict\n\npackage calc\n\nconst N = 1\n' > "$TREE/api/calc/one.go"
  printf '//go:build strict\n\npackage calc\n\nconst N = 2\n' > "$TREE/api/calc/two.go"
  _go_file api/calc/n_test.go - 'TestN|if N != 1 { t.Fatal(N) }'
  _go_file api/calc/not_test.go '//go:build !strict' 'TestNot|'
  _commit tags
  _story '- `api/calc/n_test.go`'
  _go_command 'cd api && go test -tags=strict ./...'
  _check
  _exit_is 2
  [ "$(jq -c '.suites[0].files[0].build_tags' "$(_evidence)")" = '["strict"]' ]
  _go_command 'cd api && go test ./...'
  _check
  _exit_is 0
  # Tags that leave the file out are no reason to run it without them.
  _story '- `api/calc/not_test.go`'
  _go_command 'cd api && go test -tags strict,other ./...'
  _refuses 'api/calc/not_test.go' 'go does not compile the file with the build tags of the command'
}

@test "check-merged: a file with a build tag runs as the tier that sets the tag runs it" {
  _go_project
  _story '- `api/calc/store_test.go`'
  _go_command 'go test ./...' 'cd api && DB=s3cret go test -tags=integration ./...'
  _go_refuses 'api/calc/store_test.go' 'test_execution.tier_2.command: it sets a variable (DB)'
  ! cat "$(_report)" "$(_evidence)" - <<<"$output" | grep -q s3cret || return 1
  _go_command 'go test ./...' 'cd api && go vet ./... && go test -race -tags=other,integration ./...'
  _check
  _exit_is 0
  [ "$(jq -c '.suites[0].files[0].build_tags' "$(_evidence)")" = '["integration","other"]' ]
  grep -F '**Note:**' "$(_report)" | _has 'does not pass on: -race;'
  grep -F '**Note:**' "$(_report)" | _has 'not run by this check: go,'
}

# _no_module_note <there|none> [text]
_no_module_note() {
  _check
  _exit_is 0
  if [ "$1" = none ]; then
    ! grep -F '**Note:** the go test command of' "$(_report)" || return 1
  else
    grep -F '**Note:** the go test command of' "$(_report)" | _has "$2" || { cat "$(_report)"; return 1; }
  fi
}

@test "check-merged: the example for a go command of another folder keeps its build tags and quotes the folder" {
  _go_project
  _story '- `api/calc/store_test.go`'
  _go_command 'go test -tags=integration ./...'
  _no_module_note there "for example 'cd \"api\" && go test -tags=integration ./...'"
  # Said as it stands, the example runs the file, also in a folder with a blank.
  mv "$TREE/api" "$TREE/my api"
  _commit blank
  _story '- `my api/calc/store_test.go`'
  _go_command 'go test -tags=integration ./...'
  _no_module_note there "for example 'cd \"my api\" && go test -tags=integration ./...'"
  local example
  example="$(grep -F '**Note:** the go test command of' "$(_report)" | sed "s/.*for example '//; s/'\$//")"
  run bash -c 'cd "$1" && eval "$2 -v"' _ "$TREE" "$example"
  [ "$status" -eq 0 ]
  [[ "$output" == *'--- PASS: TestStore'* ]] || { echo "$output"; return 1; }
}

@test "check-merged: a go test command that does not run from the folder it starts in is named, with the way to repair it" {
  _go_project
  _story '- `api/calc/plain_test.go`'
  local text='does not run from the folder it starts in (the top of the code tree), because go finds no module for it there'
  _go_command 'go test ./...'
  # So says go itself.
  run bash -c 'cd "$1" && GOWORK=off go test ./...' _ "$TREE"
  [ "$status" -ne 0 ]
  _no_module_note there "test_execution.tier_1.command $text"
  _no_module_note there "from their own module folder; start go test there, for example 'cd \"api\" && go test ./...'"
  jq -e '[.diagnostics[] | select(startswith("the go test command of"))] | length == 1' "$(_evidence)"
  _gate PASSED
  _exit_is 0
  # The default command of a Go stack, and one good call beside a bad one.
  printf 'stacks: [{name: svc, language: go, paths: ["api/**"]}]\n' >> "$CONFIG"
  _no_module_note there "stack svc $text"
  local command
  for command in 'cd api && go test ./... && cd .. && go test ./...' 'go test ./... && cd api && go test ./...'; do
    _go_command "$command"
    _no_module_note there "$text"
  done
  # A file behind a build tag that no command sets.
  _story '- `api/calc/store_test.go`'
  _go_command 'go test ./...'
  _no_module_note there "$text"
  # A command that runs is not named.
  _story '- `api/calc/plain_test.go`'
  for command in 'cd api && go test ./...' 'cd api && go test ./calc ./gone'; do
    _go_command "$command"
    _no_module_note none
  done
  # With a go.work go reaches the module by its folder, but not with ./... from above it.
  printf 'go 1.21\n\nuse ./api\n' > "$TREE/go.work"
  _commit work
  _go_command 'go test ./api/...'
  _no_module_note none
  _go_command 'go test ./...'
  _no_module_note there "$text"
}

@test "check-merged: the build tag of a tier that steps in for the command of a stack is named in the report" {
  _go_project
  _go_file api/calc/more_test.go '//go:build integration' 'TestMore|'
  _commit more
  _story '- `api/calc/store_test.go`' '- `api/calc/more_test.go`' '- `api/calc/plain_test.go`'
  _go_command 'cd api && go test ./...' 'cd api && go test -tags=integration ./...'
  # Without a stack the tier is the command of the project for these files.
  _check
  _exit_is 0
  ! grep -qF '**Note:** build tags of' "$(_report)" || return 1
  printf 'stacks: [{name: svc, language: go, paths: ["api/**"], test_cmd: "cd api && go test ./..."}]\n' >> "$CONFIG"
  _check
  _exit_is 0
  grep -F '**Note:** build tags of test_execution.tier_2.command (integration) were used for' "$(_report)" \
    | _has 'api/calc/store_test.go, api/calc/more_test.go: go test of stack svc leaves these files out' || { cat "$(_report)"; return 1; }
  jq -e '[.diagnostics[] | select(startswith("build tags of"))] | length == 1' "$(_evidence)"
  # A stack that sets the tag itself needs no other command.
  sed 's|test_cmd: "cd api && go test |&-tags=integration |' "$CONFIG" > "$CONFIG.own"; cp "$CONFIG.own" "$CONFIG"
  _story '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  ! grep -qF '**Note:** build tags of' "$(_report)" || return 1
}

@test "check-merged: options of go test that change a result are not passed on, and the report names them" {
  _go_project
  _story '- `api/calc/plain_test.go`'
  _go_command 'cd api && go test -race --short -vet=off -v -count=1 -timeout 5m -coverprofile=c.out ./... -args -deep'
  _check
  _exit_is 0
  grep -F '**Note:**' "$(_report)" | _has "options of the project's go test command that this check does not pass on: -args, -race, -short, -vet;"
  jq -e '[.diagnostics[] | select(startswith("options of the project"))] | length == 1' "$(_evidence)"
  ! jq -r '.suites[].command' "$(_evidence)" | grep -qE 'race|short|deep' || return 1
  _gate PASSED
  _exit_is 0
  _go_command 'cd api && go test -v -count=1 -tags=integration ./...'
  _check
  _exit_is 0
  ! grep -qF '**Note:**' "$(_report)" || return 1
}

@test "check-merged: a conditional Go skip is not taken for the written one of a test with a longer name" {
  _go_project
  _go_file api/calc/names_test.go - 'TestA|if len(os.Args) > 0 { t.Skip("no service") }' 'TestRuns|' \
    '=func TestAB(t *testing.T) { t.Skip("later") }'
  _commit names
  _story '- `api/calc/names_test.go`' '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [[ "$(_result)" == *'skipped by the run: TestA (no service)'* ]] || { _result; return 1; }
  # The evidence says it once.
  [ "$(jq '[.diagnostics[] | select(contains("TestA (no service)"))] | length' "$(_evidence)")" = 1 ]
  [[ "$(_result)" != *'TestAB ('* ]] || { _result; return 1; }
  _not_eligible
}

# ---------- Go tests, run with the real go command ----------

# _go_file <path> <build line or -> <NAME|body, or =line>...: a Go test file.
# "NAME|body" is a test function, "=line" is copied as it is.
_go_file() {
  local path="$TREE/$1" build="$2" package item; shift 2
  mkdir -p "$(dirname "$path")"
  package="$(basename "$(dirname "$path")")"
  { [ "$build" = - ] || printf '%s\n\n' "$build"
    printf 'package %s\n\nimport (\n\t"flag"\n\t"os"\n\t"os/exec"\n\t"testing"\n\t"time"\n)\n\n' "${GO_PACKAGE:-$package}"
    printf 'var _, _, _, _, _ = flag.Lookup, os.Args, exec.Command, testing.Short, time.Now\n\n'
    for item in "$@"; do
      case "$item" in
        =*) printf '%s\n' "${item#=}" ;;
        *) printf 'func %s(t *testing.T) { os.WriteFile("%s/go-%s", nil, 0o644); %s }\n' "${item%%|*}" "$RAN" "${item%%|*}" "${item#*|}" ;;
      esac
    done; } > "$path"
}

# _go_module <folder>: its go.mod, written here because a committed one would be
# taken for a module of this repository.
_go_module() {
  mkdir -p "$TREE/$1"
  printf 'module example.com/%s\n\ngo 1.21\n' "$1" > "$TREE/$1/go.mod"
}

# _go_project: a module below the top of the repository. Its package calc has a
# plain test and one behind a build tag. A missing go fails the test.
_go_project() {
  command -v go >/dev/null || { echo 'the go command is needed for this test'; return 1; }
  # One build cache for all tests of this run, outside of the checkout.
  export GOCACHE="$BATS_RUN_TMPDIR/gocache"
  _go_module api
  _go_file api/calc/plain_test.go - 'TestPlain|'
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|'
  _go_config
  _commit go
}

_go_config() { # _go_config [limit of tier 1] [limit of tier 2]
  { printf 'project_path: tree\ntest_execution:\n'
    printf '  tier_1:\n    placement: local\n    command: "bats tests && go test ./..."\n    timeout_seconds: %s\n' "${1:-120}"
    printf '  tier_2:\n    placement: ci-pre-merge\n    command: "cd api && go test -tags=integration ./..."\n    timeout_seconds: %s\n' "${2:-900}"
  } > "$CONFIG"
}

# _go_refuses <text>...: refused before anything ran.
_go_refuses() {
  _refuses "$@"
  [ -z "$(ls "$RAN")" ] || { echo "something ran: $(ls "$RAN")"; return 1; }
}

# _go_shim <sh lines>: a go command that runs the lines first, then the real one.
_go_shim() {
  local real; real="$(command -v go)"
  mkdir -p "$TEST_TMP/shim"
  { printf '#!/usr/bin/env bash\n%s\n' "$1"; printf 'exec "%s" "$@"\n' "$real"; } > "$TEST_TMP/shim/go"
  chmod +x "$TEST_TMP/shim/go"
}

# One line per listed Go file: path, part of the run, executed, skipped.
_go_files() {
  jq -r --arg t "$(cd "$TREE" && pwd -P)/" '[.suites[] | select(.name == "go") | .files[]
    | "\(.file | ltrimstr($t)):\(.part_of_run):\(.pass_count + .fail_count):\(.skip_count)"] | sort | join(" ")' "$(_evidence)"
}

@test "check-merged: listed Go tests run from their own module with the tags of their build line" {
  _go_project
  _go_module tools
  _go_file tools/lint/lint_test.go - 'TestLint|'
  # Not listed, in the same package: it must not run.
  _go_file api/calc/other_test.go - 'TestOther|t.Fatal("not listed")'
  _commit modules
  _story '- `tests/listed.bats`' '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`' '- `tools/lint/lint_test.go`'
  _check
  _exit_is 0
  [ -e "$RAN/go-TestPlain" ]
  [ -e "$RAN/go-TestStore" ]
  [ -e "$RAN/go-TestLint" ]
  [ ! -e "$RAN/go-TestOther" ]
  [ "$(jq -r '[.suites[] | "\(.name):\(.pass_count):\(.exit_code)"] | sort | join(" ")' "$(_evidence)")" = 'bats:1:0 go:3:0' ]
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:1:0 api/calc/store_test.go:true:1:0 tools/lint/lint_test.go:true:1:0' ]
  # Module folder, tags and time limit of every run.
  [ "$(jq -c '[.suites[] | select(.name == "go") | .files[] | [.module_folder, .build_tags, .time_limit_seconds > 110, .time_limit_seconds > 800]] | sort' "$(_evidence)")" \
    = '[["api",[],true,false],["api",["integration"],true,true],["tools",[],true,false]]' ]
  grep -F 'api/calc/store_test.go' "$(_report)" | grep -F 'module api' | grep -F 'tags integration' | _has 'time limit'
  _gate PASSED
  _exit_is 0
}

@test "go: plain go test leaves a tagged file out and ends with 0" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|t.Fatal("broken")'
  cd "$TREE/api"
  run go test -v ./calc
  _exit_is 0
  [[ "$output" == *TestPlain* ]] || return 1
  [[ "$output" != *TestStore* ]] || return 1
  run go test -v -tags=integration ./calc
  _exit_is 1
}

@test "check-merged: a failing Go test behind a build tag is run and reported as failed" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|t.Fatal("broken")'
  _commit red
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 2
  grep -qE '^not ok .*TestStore' "$(_report)"
  _not_eligible
}

@test "check-merged: without the tag in the go command the left-out file is named and nothing passes" {
  _go_project
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _go_shim 'if [ "$1" = test ]; then for a in "$@"; do shift; case "$a" in -tags=*) ;; *) set -- "$@" "$a" ;; esac; done; fi'
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 3
  [ ! -e "$RAN/go-TestStore" ]
  [[ "$(_result)" == *'api/calc/store_test.go'*'not part of the run'* ]] || return 1
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:1:0 api/calc/store_test.go:false:0:0' ]
  _not_eligible
}

@test "check-merged: a package reported as ok without an entry for the listed file is no proof" {
  _go_project
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _go_shim 'case "$*" in test*TestStore*)
    printf "%s\n" "{\"Action\":\"run\",\"Package\":\"p\",\"Test\":\"TestPlain\"}" "{\"Action\":\"pass\",\"Package\":\"p\",\"Test\":\"TestPlain\"}" \
      "{\"Action\":\"output\",\"Package\":\"p\",\"Output\":\"ok  p 0.1s TestStore\\n\"}" "{\"Action\":\"pass\",\"Package\":\"p\"}"; exit 0 ;; esac'
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 3
  [[ "$(_result)" == *'api/calc/store_test.go'*'not part of the run'* ]] || return 1
  _not_eligible
}

@test "check-merged: a Go file that this host cannot compile is refused by name before anything runs" {
  _go_project
  local other=windows; [ "$(go env GOHOSTOS)" != windows ] || other=linux
  _go_file api/calc/host_test.go "//go:build $other && integration" 'TestHost|'
  _go_file "api/calc/name_${other}_test.go" - 'TestName|'
  _go_file api/calc/never_test.go '//go:build ignore' 'TestNever|'
  _go_file api/calc/cgo_test.go '//go:build cgo' 'TestCgo|'
  _go_file loose/loose_test.go - 'TestLoose|'
  _commit host
  _story '- `tests/listed.bats`' '- `api/calc/plain_test.go`' '- `api/calc/host_test.go`'
  _go_refuses 'api/calc/host_test.go' "//go:build $other && integration" 'cannot be met on this host'
  _story '- `api/calc/plain_test.go`' "- \`api/calc/name_${other}_test.go\`"
  _go_refuses "api/calc/name_${other}_test.go" 'its file name'
  _story '- `api/calc/plain_test.go`' '- `api/calc/never_test.go`'
  _go_refuses 'api/calc/never_test.go' '//go:build ignore'
  _story '- `api/calc/plain_test.go`' '- `api/calc/cgo_test.go`'
  CGO_ENABLED=0 _go_refuses 'api/calc/cgo_test.go' '//go:build cgo'
  _story '- `api/calc/plain_test.go`' '- `loose/loose_test.go`'
  _go_refuses 'loose/loose_test.go' 'no go.mod above it'
}

@test "check-merged: build lines of every form get the tags they need, contradicting ones in separate runs" {
  _go_project
  _go_file api/calc/not_test.go '//go:build !integration' 'TestNot|'
  _go_file api/calc/or_test.go '//go:build (e2e || integration) && !slow' 'TestOr|'
  _go_file api/calc/and_test.go '//go:build e2e && slow && go1.18' 'TestAnd|'
  _go_module old
  printf 'module example.com/old\n\ngo 1.16\n' > "$TREE/old/go.mod"
  _go_file old/calc/old_test.go '// +build e2e,!slow' 'TestOld|'
  _commit forms
  _story '- `api/calc/store_test.go`' '- `api/calc/not_test.go`' '- `api/calc/or_test.go`' '- `api/calc/and_test.go`' '- `old/calc/old_test.go`'
  _check
  _exit_is 0
  # For "e2e || integration" the tag that a tier names is taken.
  [ "$(jq -Sc '[.suites[0].files[] | {(.file | split("/") | last): .build_tags}] | add' "$(_evidence)")" \
    = '{"and_test.go":["e2e","slow"],"not_test.go":[],"old_test.go":["e2e"],"or_test.go":["integration"],"store_test.go":["integration"]}' ]
  [ "$(jq '.suites[0].pass_count' "$(_evidence)")" = 5 ]
}

@test "check-merged: a Go build line with too many tags to try is refused by name" {
  _go_project
  _go_file api/calc/many_test.go '//go:build a1 && a2 && a3 && a4 && a5 && a6 && a7' 'TestMany|'
  _commit many
  _story '- `api/calc/plain_test.go`' '- `api/calc/many_test.go`'
  _go_refuses 'api/calc/many_test.go' 'more than 6 tags' 'verdict=UNVERIFIED'
}

@test "check-merged: a listed Go helper file is part of the run it was compiled into, and refused alone" {
  _go_project
  _go_file api/calc/helper_test.go '//go:build integration' '=func help(t *testing.T) { t.Helper() }'
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|help(t)'
  _commit helper
  _story '- `api/calc/helper_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  [ "$(_go_files)" = 'api/calc/helper_test.go:true:0:0 api/calc/store_test.go:true:1:0' ]
  _gate PASSED
  _exit_is 0
  mv "$RAN" "$TEST_TMP/ran-before"; mkdir "$RAN"
  _story '- `api/calc/helper_test.go`' '- `api/calc/plain_test.go`'
  _go_refuses 'api/calc/helper_test.go' 'holds no test' 'list a test file of its package'
}

@test "check-merged: a Go skip is intended only as the first statement of its test, every other one stops the pass" {
  _go_project
  # Every form is a file of its own in one story, and each is judged alone.
  local body n=0 list=() part
  _go_file api/calc/away_test.go - '=func away(t *testing.T) { t.Skip("no text helps") }'
  for body in 'if os.Getenv("DB") == "" { t.Skip("requires minio") }' 'if os.Getenv("DB") == "" { t.Skipf("set %s=1 to run", "DB") }' \
    'x := 1; _ = x; t.Skip("flaky on Tuesdays")' 'away(t)' 'func() { t.Skip("later") }()' '{ t.SkipNow() }' \
    't.Run("one", func(t *testing.T) { t.Skip("later") })' '/* t.Skip() */ _ = "{ t.Skip()"; t.SkipNow()'; do
    n=$((n + 1))
    _go_file "api/calc/r${n}_test.go" - "TestRuns$n|" "=func TestSkips$n(t *testing.T) { $body }"
    list+=("- \`api/calc/r${n}_test.go\`")
  done
  _commit run
  _story "${list[@]}"
  _check
  _exit_is 3
  # The text without file and line, and no word that is said to have decided.
  [[ "$(_result | sed 's|api/calc/r[0-9]_test.go||g')" != *'_test.go:'* && "$(_result)" != *'stopped by'* ]] || { _result; return 1; }
  while [ "$n" -gt 0 ]; do
    part="$(_result | awk -v f="api/calc/r${n}_test.go" 'BEGIN { RS = "skipped by the run: " } index($0, f) { print }')"
    [[ "$part" == "TestSkips$n"*'start the service'*'UNVERIFIED'*'first statement'* ]] || { echo "form $n: $part"; _result; return 1; }
    n=$((n - 1))
  done
  _not_eligible

  list=() n=0
  for body in 't.Skip("the database server is not decided yet") }' 't.Skipf("needs %s", "minio"); t.Fatal("no") }' 't.SkipNow() }' \
    $'\n\n\t// a remark { with t.Fatal\n\t/* and\n\tanother */ t.Skip(\n\t\t"docker")\n\tt.Fatal("no")\n}'; do
    n=$((n + 1))
    _go_file "api/calc/w${n}_test.go" - "TestWritten$n|" "=func TestSkips$n(t *testing.T) { $body"
    list+=("- \`api/calc/w${n}_test.go\`")
  done
  git -C "$TREE" rm -q --cached api/calc/r?_test.go
  rm "$TREE"/api/calc/r?_test.go
  _go_file api/calc/forms_test.go - 'TestForms|' \
    $'=func TestSkips(\n\ttb *testing.T,\n) {\n\ttb.Skip("the server is not decided yet")\n}' $'=func FuzzSkips(f *testing.F) {\n\tf.Skip("later")\n}'
  _commit written
  _story "${list[@]}" '- `api/calc/forms_test.go`'
  _check
  _exit_is 0
  while [ "$n" -gt 0 ]; do
    grep -qF "api/calc/w${n}_test.go: TestSkips$n (skip: " "$(_report)" || { echo "not named: form $n"; return 1; }
    n=$((n - 1))
  done
  grep -qF 'api/calc/forms_test.go: TestSkips (skip: the server is not decided yet)' "$(_report)"
  _gate PASSED
  _exit_is 0
}

@test "check-merged: a Go test that fails itself while its subtests pass is named as failed" {
  _go_project
  _go_file api/calc/plain_test.go - 'TestPlain|t.Run("one", func(t *testing.T) {}); t.Error("after the subtests")'
  _commit parent
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 2
  grep -qE '^not ok [0-9]+ TestPlain$' "$(_report)"
  jq -e '.suites[0] | .pass_count == 1 and .fail_count == 1' "$(_evidence)"
  _not_eligible
}

@test "check-merged: a Go test that only prints the words of a failed build is not a failed build" {
  _go_project
  _go_file api/calc/plain_test.go - 'TestPlain|os.Stdout.WriteString("saw [build failed] in log\nFAIL\tx [build failed]\n")'
  _commit words
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 0
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:1:0' ]
}

@test "check-merged: a Go test whose subtests were all skipped is not an executed test" {
  _go_project
  _go_file api/calc/plain_test.go - 'TestPlain|t.Run("one", func(t *testing.T) { t.Skip("later") })'
  _commit subtests
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [ "$(_go_files)" = 'api/calc/plain_test.go:true:0:1' ]
  [[ "$(_result)" == *'all its tests were skipped'* ]] || return 1
  _not_eligible
}

_go_run_at_the_limit() {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' \
    "TestStore|c := exec.Command(\"sh\", \"-c\", \"trap '' TERM; echo \$\$ > $RAN/child.pid; for n in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do sleep 1; done\"); c.Run()"
  _go_file api/calc/zlast_test.go '//go:build integration' 'TestLast|'
  _commit hang
  # The build cache is filled, so that the short limit is not used up by compiling.
  (cd "$TREE/api" && go test -run '^$' ./calc && go test -run '^$' -tags=integration ./calc)
  _go_config 120 5
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`' '- `api/calc/zlast_test.go`'
  _check
  _exit_is 3
  local child
  child="$(cat "$RAN/child.pid")"
  [ -n "$child" ]
  if kill -0 "$child" 2>/dev/null; then kill -9 "$child"; echo 'the child process was still there'; return 1; fi
  [[ "$(_result)" == *'time limit reached'*'go'*'5 seconds'*'test_execution.tier_2.timeout_seconds'* ]] || return 1
  [[ "$(_result)" == *'not finished: api/calc/store_test.go, api/calc/zlast_test.go'* ]] || return 1
  [[ "$(_result)" != *'failed'* ]] || return 1
  [ ! -e "$RAN/go-TestLast" ]
  _not_eligible
}

_go_files_of_two_tiers() {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|time.Sleep(4 * time.Second)'
  _commit slow
  # Fill the build cache, so that the short limit is not used up by compiling.
  (cd "$TREE/api" && go test -run '^$' ./calc && go test -run '^$' -tags=integration ./calc)
  _go_config 3 60
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  jq -e '.suites | length == 1' "$(_evidence)"
}

@test "check-merged: a Go run at the time limit ends with its child process, and files of different tiers do not share one limit" {
  _together _go_run_at_the_limit _go_files_of_two_tiers
}

@test "check-merged: the time limit of the project is passed on to go test" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' \
    "TestStore|os.WriteFile(\"$RAN/limit\", []byte(flag.Lookup(\"test.timeout\").Value.String()), 0o644)"
  _commit limit
  _story '- `api/calc/store_test.go`'
  _check
  _exit_is 0
  # Tier 2 names the tag: 900 seconds and a little more, not the 10 minutes of go.
  [[ "$(cat "$RAN/limit")" == 15m* ]] || { cat "$RAN/limit"; return 1; }
}

# _module_proxy: a folder that serves the module example.invalid/dep as a proxy does, and
# settings of a user who lets go download it and change go.mod and go.sum.
_module_proxy() {
  local dir="$TEST_TMP/proxy/example.invalid/dep/@v" source="$TEST_TMP/zip"
  mkdir -p "$dir" "$source"
  printf 'module example.invalid/dep\n\ngo 1.21\n' > "$dir/v1.0.0.mod"
  printf '{"Version":"v1.0.0","Time":"2020-01-01T00:00:00Z"}\n' > "$dir/v1.0.0.info"
  printf 'v1.0.0\n' > "$dir/list"
  cat > "$source/main.go" <<'GO'
package main

import (
	"archive/zip"
	"os"
)

func main() {
	file, err := os.Create(os.Args[1])
	if err != nil {
		panic(err)
	}
	out := zip.NewWriter(file)
	for name, text := range map[string]string{"go.mod": "module example.invalid/dep\n\ngo 1.21\n", "dep.go": "package dep\n"} {
		part, err := out.Create("example.invalid/dep@v1.0.0/" + name)
		if err != nil {
			panic(err)
		}
		if _, err := part.Write([]byte(text)); err != nil {
			panic(err)
		}
	}
	if err := out.Close(); err != nil {
		panic(err)
	}
}
GO
  (cd "$source" && GO111MODULE=off go run main.go "$dir/v1.0.0.zip")
  # -modcacherw: the folder of the test can be removed afterwards.
  export GOFLAGS='-mod=mod -modcacherw' GOPROXY="file://$TEST_TMP/proxy" GONOSUMDB='*' GOSUMDB=off GOMODCACHE="$TEST_TMP/modcache"
}

@test "check-merged: a missing Go module is refused, nothing is downloaded and go.mod stays as it is" {
  _go_project
  _go_file api/calc/dep_test.go - 'TestDep|'
  sed 's|"flag"|"flag"; _ "example.invalid/dep"|' "$TREE/api/calc/dep_test.go" > "$TEST_TMP/dep"
  cp "$TEST_TMP/dep" "$TREE/api/calc/dep_test.go"
  _commit dep
  _story '- `api/calc/dep_test.go`'
  _module_proxy
  _tree_state > "$TEST_TMP/before"
  # Not even when the user lets go change go.mod on its own.
  _go_refuses 'api/calc/dep_test.go' 'example.invalid/dep' 'go mod download'
  [ ! -e "$GOMODCACHE/example.invalid" ]
  [ ! -e "$GOMODCACHE/cache/download/example.invalid" ]
  # The same when only the line in go.sum is missing.
  printf '\nrequire example.invalid/dep v1.0.0\n' >> "$TREE/api/go.mod"
  _commit require
  _tree_state > "$TEST_TMP/before"
  _go_refuses 'api/calc/dep_test.go' 'example.invalid/dep'
  _tree_state > "$TEST_TMP/after"
  cmp "$TEST_TMP/before" "$TEST_TMP/after"
  [ ! -e "$GOMODCACHE/example.invalid" ]
  # With the same settings plain go does download the module and does write go.sum: the
  # refusals above are not only a module that nobody serves.
  (cd "$TREE/api" && go test ./calc)
  mv "$RAN" "$TEST_TMP/ran-plain-go"; mkdir "$RAN"
  [ -d "$GOMODCACHE/example.invalid/dep@v1.0.0" ]
  [ -f "$TREE/api/go.sum" ]
  # With go.mod and go.sum complete and an empty cache, go would only have to download it.
  _commit sum
  GOMODCACHE="$TEST_TMP/modcache-2" _go_refuses 'api/calc/dep_test.go' 'example.invalid/dep'
  [ ! -e "$TEST_TMP/modcache-2/example.invalid" ]
  [ ! -e "$TEST_TMP/modcache-2/cache/download/example.invalid/dep/@v/v1.0.0.zip" ]
  # Now it is in the cache of the user, and go.sum still is not written by the check.
  rm "$TREE/api/go.sum"
  _commit "no sum"
  _go_refuses 'api/calc/dep_test.go' 'example.invalid/dep'
  [ ! -e "$TREE/api/go.sum" ]
}

@test "check-merged: a Go test that prints very much is read in one go, and output without end is not read" {
  _go_project
  _go_file api/calc/loud_test.go - 'TestLoud|for i := 0; i < 200000; i++ { println("a line of output") }; t.Log("last words"); t.Skip("the reason")' \
    'TestQuiet|'
  _commit loud
  _story '- `api/calc/loud_test.go`'
  # Reading with the square of the lines takes minutes for this.
  run perl -e 'alarm 100; exec @ARGV' bash "$CHECK" "$KEY" --commit "$HEAD_X" --code-tree "$TREE" --story-file "$STORY" --config "$CONFIG" --out-dir "$OUT"
  _exit_is 3
  [[ "$(_result)" == *'skipped by the run: TestLoud ('*'the reason)'* ]] || { _result; return 1; }
  [ "$(jq '.suites[0].pass_count' "$(_evidence)")" = 1 ]
  # Output beyond the limit: go reports a pass, and still nothing is proven.
  _go_shim 'case " $* " in *" test "*) echo "{\"Action\":\"pass\",\"Package\":\"x\",\"Test\":\"TestPlain\"}"; head -c 100000001 /dev/zero | tr "\0" x; exit 0 ;; esac'
  _story '- `api/calc/plain_test.go`'
  PATH="$TEST_TMP/shim:$PATH" _check
  _exit_is 3
  jq -r '.diagnostics[]' "$(_evidence)" | _has 'the output of go test for api/calc/plain_test.go is larger than 100000000 bytes and is not read'
  # The result names the reason, and does not say that go reported nothing.
  [[ "$(_result)" == *'api/calc/plain_test.go (not part of the run: the output of go test for api/calc/plain_test.go is larger than 100000000 bytes'* ]] || { _result; return 1; }
  [[ "$(_result)" != *'reported no result'* ]] || return 1
  _not_eligible
}

@test "check-merged: what a Go test prints is readable for the user only" {
  _go_project
  _story '- `api/calc/plain_test.go`'
  _private_outputs
}

@test "check-merged: vendored packages and a go.work of the checkout are used, a go.work above it is not" {
  _go_project
  _go_module lib
  mkdir -p "$TREE/lib/sum" "$TREE/api/vendor/example.com/dep"
  printf 'package sum\n\nfunc Two() int { return 2 }\n' > "$TREE/lib/sum/sum.go"
  _go_file api/calc/work_test.go - 'TestWork|if sum.Two() != 2 { t.Fatal() }'
  sed 's|"flag"|"example.com/lib/sum"; "flag"|' "$TREE/api/calc/work_test.go" > "$TEST_TMP/work"
  cp "$TEST_TMP/work" "$TREE/api/calc/work_test.go"
  mv "$TREE/api/vendor" "$TEST_TMP/vendor"
  _commit work
  printf 'go 1.21\n\nuse (\n\t./tree/api\n\t./tree/lib\n)\n' > "$TEST_TMP/go.work"
  _story '- `api/calc/work_test.go`'
  _go_refuses 'api/calc/work_test.go' 'example.com/lib/sum'
  printf 'go 1.21\n\nuse (\n\t./api\n\t./lib\n)\n' > "$TREE/go.work"
  _commit go-work
  _check
  _exit_is 0
  mv "$TREE/go.work" "$TEST_TMP/used.work"
  mkdir -p "$TREE/api/vendor/example.com/lib/sum"
  cp "$TREE/lib/sum/sum.go" "$TREE/api/vendor/example.com/lib/sum/"
  printf '\nrequire example.com/lib v1.0.0\n' >> "$TREE/api/go.mod"
  printf '# example.com/lib v1.0.0\n## explicit; go 1.21\nexample.com/lib/sum\n' > "$TREE/api/vendor/modules.txt"
  _commit vendor
  _check
  _exit_is 0
}

@test "check-merged: a Go package that does not compile, or a test that panics, fails the check" {
  _go_project
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|nope()'
  _commit build
  _story '- `api/calc/plain_test.go`' '- `api/calc/store_test.go`'
  _check
  _exit_is 2
  grep -E '^not ok .*could not be built' "$(_report)" | _has 'undefined: nope'
  _not_eligible
  _go_file api/calc/store_test.go '//go:build integration' 'TestStore|panic("boom")' 'TestAfter|'
  _commit panic
  _check
  _exit_is 2
  grep -qE '^not ok .*TestStore' "$(_report)"
  _not_eligible
}

@test "check-merged: a TestMain that ends without running the tests is not a pass" {
  _go_project
  _go_file api/calc/main_test.go - '=func TestMain(m *testing.M) { os.Exit(0) }'
  _commit main
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [[ "$(_result)" == *'api/calc/plain_test.go'*'not part of the run'* ]] || return 1
  _not_eligible
}

@test "check-merged: Go test names come from code, not from comments or texts" {
  _go_project
  _go_file api/calc/names_test.go - '=/*' '=func TestInComment(t *testing.T) {' '=*/' \
    '=var text = `' '=func TestInText(t *testing.T) {' '=`' '=func Testify() string { return text + "/*" }' 'Test_real|Testify()' \
    '=func FuzzSeed(f *testing.F) { f.Add(1); f.Fuzz(func(t *testing.T, n int) {}) }' \
    '=func ExampleTestify() {}' '=func BenchmarkIt(b *testing.B) { b.Fatal("benchmarks do not run") }'
  _commit names
  _story '- `api/calc/names_test.go`'
  _check
  _exit_is 0
  # The real test and the seed of the fuzz test; an example without output does not run.
  [ "$(_go_files)" = 'api/calc/names_test.go:true:2:0' ]
}

@test "check-merged: a Go test name that two files of the package share is no proof" {
  _go_project
  GO_PACKAGE=calc_test _go_file api/calc/outer_test.go - 'TestPlain|'
  _commit twice
  _story '- `api/calc/plain_test.go`'
  _check
  _exit_is 3
  [[ "$output" == *'more than one result for TestPlain'* ]] || return 1
  _not_eligible
}

@test "check-merged: a Go file with only benchmarks is not a pass and says why" {
  _go_project
  _go_file api/calc/bench_test.go - '=func BenchmarkIt(b *testing.B) {}'
  _commit bench
  _story '- `api/calc/bench_test.go`'
  _go_refuses 'api/calc/bench_test.go' 'holds no test' 'benchmarks do not count'
}

@test "check-merged: a missing go command and a file name that fits two modules are refused" {
  _go_project
  _go_module tools
  _go_file tools/calc/plain_test.go - 'TestPlain|'
  _commit two
  _story '- `plain_test.go`'
  _go_refuses 'plain_test.go'
  _story '- `api/calc/plain_test.go`'
  _path_without go
  PATH="$TEST_TMP/path" BATS_SAVED_PATH="$TEST_TMP/path" _go_refuses 'api/calc/plain_test.go' 'go is not installed'
}

@test "check-merged: the evidence of a Go run uses only fields the schema declares" {
  _go_project
  _go_file api/calc/helper_test.go - '=func help() {}'
  _commit helper
  _story '- `api/calc/plain_test.go`' '- `api/calc/helper_test.go`'
  _check
  _exit_is 0
  jq -e --slurpfile s "$SCRIPTS_DIR/../schemas/execution-evidence.schema.json" '$s[0].properties.suites.items.properties.files.items.properties as $p
    | all(.suites[].files[]; (keys - ($p | keys)) == [] and has("module_folder") and has("build_tags") and has("time_limit_seconds"))' "$(_evidence)"
}

@test "runner: --pick-runner names the module folder and the time limit of a Go file" {
  _go_project
  _pick api/calc/plain_test.go
  _exit_is 0
  [ "$output" = "$(printf 'go\tapi\t120\ttest_execution.tier_1.command')" ]
  # The tier whose command names the tag gives the limit.
  _pick api/calc/store_test.go
  _exit_is 0
  [ "$output" = "$(printf 'go\tapi\t900\ttest_execution.tier_2.command')" ]
}

@test "runner: a Go file is found through a link to the code tree, with and without a go.work" {
  _go_project
  ln -s "$TREE" "$TEST_TMP/link"
  _pick api/calc/store_test.go "$TEST_TMP/link"
  _exit_is 0
  printf 'go 1.21\n\nuse ./api\n' > "$TREE/go.work"
  _pick api/calc/store_test.go "$TEST_TMP/link"
  _exit_is 0
  [ "$output" = "$(printf 'go\tapi\t900\ttest_execution.tier_2.command')" ]
}

# ---------- before and after merge, tests of other stories ----------

# _checkout <commit>: a clean checkout of that commit in a folder of its own,
# with the runner of the web folder installed, as a reviewer makes one.
_checkout() {
  local dir="$TEST_TMP/checkout-$1"
  if [ ! -d "$dir" ]; then
    git -C "$REPO" worktree add -q --detach "$dir" "$1"
  fi
  TREE="$dir"
  HEAD_X="$(git -C "$TREE" rev-parse HEAD)"
  [ ! -e "$TREE/web/package.json" ] || _js_runner vitest web
}

# _merge_story <branch>: a squash merge, so that the merged commit is another one.
_merge_story() {
  git -C "$REPO" checkout -q main
  git -C "$REPO" merge -q --squash "$1" >/dev/null
  git -C "$REPO" commit -qm "merge $1"
}

# _new_rows: the story file as it is before a review.
_new_rows() { _story "${LISTED[@]}"; }

_row_of() { awk -F'|' -v gate=" $1 " '$2 == gate { gsub(/ /, "", $3); print $3 }' "$STORY"; }

_record() { # _record <gate>
  run bash "$GATE" update --story "$KEY" --gate "$1" --verdict PASSED --sha "$HEAD_X" \
    --repo "$TREE" --report "$(_report)" --execution-evidence "$(_evidence)"
}

# Both rows are recorded as PASSED for exactly the checked commit.
_both_rows_pass() {
  _new_rows
  _check
  _exit_is 0 || return 1
  [ "$(jq -r .head_sha "$(_evidence)")" = "$HEAD_X" ] || return 1
  local gate
  for gate in 'Test Automation' 'Test Review'; do
    _record "$gate"
    _exit_is 0 || return 1
    grep -F "| $gate | PASSED |" "$STORY" | _has "| $HEAD_X |" || return 1
  done
}

# Neither row can be recorded as PASSED. For the last try the Test Automation row
# is a PASSED of this commit, written by hand, so that Test Review is refused
# because of the evidence.
_both_rows_refused() { # _both_rows_refused <exit code of the check>
  _new_rows
  _check
  _exit_is "$1" || return 1
  _record 'Test Automation'
  _exit_is 1 || return 1
  [ "$(_row_of 'Test Automation')" = UNVERIFIED ] || return 1
  sed -e 's/^| Review | Status | Report |.*/| Review | Status | Report | Reviewed SHA |/' -e 's/^|---|---|---|.*/|---|---|---|---|/' \
    -e "s/^\(| [A-Z][A-Za-z ]* | UNVERIFIED | — |\).*/\1 absent |/" \
    -e "s/^| Test Automation |.*/| Test Automation | PASSED | report.md | $HEAD_X |/" "$STORY" > "$TEST_TMP/by-hand"
  cp "$TEST_TMP/by-hand" "$STORY"
  _record 'Test Review'
  _exit_is 1 || return 1
  [[ "$output" == *evidence* ]] || { printf '%s\n' "$output" >&2; return 1; }
  [ "$(_row_of 'Test Review')" = UNVERIFIED ]
}

# _repo: a repository with a Go module and a web folder, on branch main.
_repo() {
  _js_project
  _go_project
  printf 'package calc\n\nfunc Add(a, b int) int { return a + b }\n' > "$TREE/api/calc/calc.go"
  _config_js 'bats tests && cd web && npx vitest run && cd .. && go test -tags=integration ./...'
  _commit project
  REPO="$TREE"
  git -C "$REPO" branch -M main
}

# _before_and_after <go|ts>: a story with a new test, checked at its branch
# commit and at the merged commit; green, then red, then not run.
_before_and_after() {
  _repo
  local state="$2" file commit branch
  git -C "$REPO" checkout -q -b "story-$1-$state" main
  TREE="$REPO"
  case "$1" in go) file="api/calc/${state}_test.go" ;; *) file="web/src/$state.test.ts" ;; esac
  case "$1:$state" in
    go:green)   _go_file "$file" '//go:build integration' 'TestNew|if Add(1, 2) != 3 { t.Fatal("sum") }' ;;
    go:red)     _go_file "$file" '//go:build integration' 'TestRed|t.Fatal("broken")' ;;
    go:skipped) _go_file "$file" '//go:build integration' 'TestSkipped|t.Skip("later")' ;;
    ts:green)   _js_file "$file" 'pass new' ;;
    ts:red)     _js_file "$file" 'pass new' 'fail broken' ;;
    ts:skipped) _js_file "$file" 'skip later' ;;
  esac
  _commit "$state"
  branch="$HEAD_X"
  _merge_story "story-$1-$state"
  LISTED=("- \`$file\`")
  for commit in "$branch" "$(git -C "$REPO" rev-parse main)"; do
    _checkout "$commit"
    case "$state" in
      green) _both_rows_pass ;;
      red) _both_rows_refused 2 ;;
      skipped) _both_rows_refused 3 ;;
    esac || { echo "$state at $commit" >&2; return 1; }
  done
}

@test "check-merged: a Go story can record both rows before and after its merge, and neither when a test failed or did not run" {
  _together "_before_and_after go green" "_before_and_after go red" "_before_and_after go skipped"
}

@test "check-merged: a TypeScript story can record both rows before and after its merge, and neither when a test failed or did not run" {
  _together "_before_and_after ts green" "_before_and_after ts red" "_before_and_after ts skipped"
}

_unchanged_file() { # _unchanged_file <path>
  _repo
  git -C "$REPO" checkout -q -b story main
  printf 'package calc\n\nfunc Add(a, b int) int { return b + a }\n' > "$TREE/api/calc/calc.go"
  _commit story
  local branch="$HEAD_X" file="$1" commit
  _merge_story story
  [ -z "$(git -C "$REPO" diff --name-only main~1 main -- "$file")" ]
  LISTED=('- `api/calc/calc.go`' "- \`$file\` (run, not changed)")
  for commit in "$branch" "$(git -C "$REPO" rev-parse main)"; do
    _checkout "$commit"
    _both_rows_pass || { echo "$file at $commit" >&2; return 1; }
    jq -e --arg f "/$file" '[.suites[].files[].file] | length == 1 and (.[0] | endswith($f))' "$(_evidence)"
  done
}

@test "check-merged: a story whose only listed test is an unchanged file records both rows before and after its merge" {
  _together "_unchanged_file tests/listed.bats" "_unchanged_file web/src/add.test.ts" "_unchanged_file api/calc/store_test.go"
}

# _product <Go expression> <word>: the product code of both languages.
_product() {
  printf 'package calc\n\nfunc Add(a, b int) int { return %s }\n' "$1" > "$TREE/api/calc/calc.go"
  printf '%s\n' "$2" > "$TREE/web/src/add.ts"
}

# The key of another story, put together here because it is made up.
OTHER="E$((2))-S$((7))"

# _later_test <file> <with-fix|alone>: the story of this test merges first, then
# another story brings the missing test, whose name holds that story's key.
_later_test() {
  _repo
  local own other="$OTHER" file="$1" name="TestE2S7_${2%%-*}"
  TREE="$REPO"
  if [ "$2" = with-fix ]; then _product 'a - b' broken; else _product '0 + a + b' fixed; fi
  _commit "merge story"
  own="$HEAD_X"
  case "$file" in
    *.go) _go_file "$file" - "$name|"'if Add(1, 2) != 3 { t.Fatal("sum") }' ;;
    *) _js_file "$file" "pass $other adds" 'needs web/src/add.ts fixed' ;;
  esac
  LISTED=('- `api/calc/calc.go`' "- \`$file\` (run, not changed)")
  if [ "$2" = with-fix ]; then
    # Without the fix that comes with it the test fails.
    _commit "test without the fix"
    _checkout "$HEAD_X"
    _both_rows_refused 2 || return 1
    grep -qE "^not ok .*($name|needs)\$" "$(_report)" || { cat "$(_report)" >&2; return 1; }
    TREE="$REPO"
    git -C "$TREE" reset -q --soft "$own"
    _product 'a + b' fixed
  fi
  _commit "merge $other"
  _checkout "$HEAD_X"
  _both_rows_pass || return 1
  jq -e --arg f "/$file" '[.suites[].files[]] | length == 1 and (.[0].file | endswith($f))
    and .[0].part_of_run == true and .[0].pass_count == 1 and .[0].fail_count == 0' "$(_evidence)" || return 1
  # At the commit of the story itself the file does not exist.
  mv "$RAN" "$TEST_TMP/ran-$own"; mkdir "$RAN"
  _checkout "$own"
  _new_rows
  _refuses "$file" || return 1
  [ -z "$(ls "$RAN")" ] || { echo "something ran: $(ls "$RAN")" >&2; return 1; }
}

@test "check-merged: a Go test that came in with another story counts at that commit and is refused at the story's own" {
  _together "_later_test api/calc/e2_s7_sum_test.go alone" "_later_test api/calc/e2_s7_diff_test.go with-fix"
}

@test "check-merged: a TypeScript test that came in with another story counts at that commit and is refused at the story's own" {
  _together "_later_test "web/src/$OTHER-sum.test.ts" alone" "_later_test "web/src/$OTHER-diff.test.ts" with-fix"
}
