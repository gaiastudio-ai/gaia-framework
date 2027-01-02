#!/usr/bin/env bats
# checkout-watch.bats — the guard that fails a shard when a test changes the
# checkout, .github/scripts/checkout-watch.py. Every test works in a small
# checkout of its own.

load 'test_helper.bash'

setup() {
  common_setup
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  WATCH="$REPO_ROOT/.github/scripts/checkout-watch.py"
  [ -f "$WATCH" ] || { echo "missing: $WATCH"; return 1; }
  [ "$(uname -s)" = Linux ] || skip "the guard needs inotify (Linux)"  # lint-pack:allow-skip
  SMALL="$TEST_TMP/checkout"
  mkdir -p "$SMALL/scripts" "$SMALL/empty"
  echo one > "$SMALL/scripts/tool.sh"
  git -C "$SMALL" init -q
  git -C "$SMALL" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m start
  unset GITHUB_ACTIONS
}
teardown() { common_teardown; }

# _watch <shell code>: run the code in the small checkout under the guard.
_watch() {
  run env ROOT="$SMALL" python3 -I "$WATCH" ${ALLOW:+--allow "$ALLOW"} "$SMALL" -- bash -c "cd \"\$ROOT\"; $1"
}

# _named <path> <kind>: the guard failed and named this change.
_named() {
  [ "$status" -eq 1 ] || { echo "exit $status"; echo "$output"; return 1; }
  [[ "$output" == *"'$1' was $2 in the checkout at "* ]] || { echo "$output"; return 1; }
}

@test "guard: a file that is moved away and back at once is named" {
  _watch 'mv scripts/tool.sh scripts/tool.sh.bak; mv scripts/tool.sh.bak scripts/tool.sh'
  _named scripts/tool.sh "moved away"
  _named scripts/tool.sh.bak "moved here"
  [ "$(cat "$SMALL/scripts/tool.sh")" = one ]
}

@test "guard: each kind of change is named" {
  _watch 'echo two > scripts/tool.sh; echo one > scripts/tool.sh'
  _named scripts/tool.sh written
  _watch 'touch new; rm new'
  _named new created
  _named new deleted
  _watch 'chmod 600 scripts/tool.sh; chmod 644 scripts/tool.sh'
  _named scripts/tool.sh "rights or times changed"
  _watch 'mkdir empty/below; rmdir empty/below'
  _named empty/below created
}

@test "guard: a change in a folder that is new is named" {
  _watch 'mkdir fresh; sleep 0.5; echo x > fresh/file'
  _named fresh created
  _named fresh/file written
}

@test "guard: a branch and a worktree of the real repository are named, the index is not" {
  _watch 'git status > /dev/null; git update-index --refresh'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  _watch 'git branch other'
  _named .git/refs/heads/other "moved here"
  _watch "git worktree add -q '$TEST_TMP/second' other"
  _named .git/worktrees created
}

@test "guard: reading, and writing elsewhere, is no change" {
  _watch "cat scripts/tool.sh; ls -R . > '$TEST_TMP/list'; cp -R scripts '$TEST_TMP/copy'; rm '$TEST_TMP/copy/tool.sh'"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "${lines[0]}" = one ]
  [[ "$output" != *checkout-watch* ]]
}

@test "guard: the exit code of the command is kept" {
  _watch 'exit 7'
  [ "$status" -eq 7 ]
  _watch 'touch new; exit 7'
  [ "$status" -eq 7 ]
  [[ "$output" == *"'new' was created"* ]] || { echo "$output"; false; }
  _watch 'kill -TERM $$'
  [ "$status" -eq 143 ]
}

@test "guard: the test file that runs at that moment is named, others of the computer are not" {
  # Stand-ins with the name of the program that bats starts for each file.
  printf '#!/bin/bash\n[ -z "$2" ] || eval "$2"\nsleep "$3"\n' > "$TEST_TMP/bats-exec-file"
  chmod +x "$TEST_TMP/bats-exec-file"
  "$TEST_TMP/bats-exec-file" "$TEST_TMP/stranger.bats" "" 20 3>&- &
  local stranger=$!
  _watch "'$TEST_TMP/bats-exec-file' a/mover.bats 'mv scripts/tool.sh x; mv x scripts/tool.sh' 1"
  kill "$stranger"
  _named scripts/tool.sh "moved away"
  [[ "$output" == *"running then: mover.bats"* ]] || { echo "$output"; false; }
  [[ "$output" != *stranger* ]]
}

@test "guard: only the paths of the list are let through, each with a reason" {
  ALLOW="$TEST_TMP/allow"
  printf '# comment\n\nout/*\tthe step writes there\nout\tthe same\n' > "$ALLOW"
  _watch 'mkdir out; sleep 0.5; echo x > out/a'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  _watch 'echo x > out/a; echo x > outside'
  _named outside created
  [[ "$output" != *out/a* ]]
  printf 'out/*\n' > "$ALLOW"
  _watch 'touch "$ROOT/started"'
  [ "$status" -eq 3 ]
  [[ "$output" == *"line 1: expected <pattern><TAB><reason>"* ]]
  [ ! -e "$SMALL/started" ]
  ALLOW="$TEST_TMP/gone"
  _watch 'true'
  [ "$status" -eq 3 ]
}

@test "guard: what cannot be watched is an error and the command does not start" {
  [ "$(id -u)" -ne 0 ] || skip "root may read every folder"  # lint-pack:allow-skip
  chmod 000 "$SMALL/empty"
  _watch 'touch "$ROOT/started"'
  chmod 755 "$SMALL/empty"
  [ "$status" -eq 3 ] || { echo "$output"; false; }
  [[ "$output" == *"cannot watch everything"* ]]
  [ ! -e "$SMALL/started" ]
  run python3 -I "$WATCH" "$TEST_TMP/nowhere" -- true
  [ "$status" -eq 3 ]
  run python3 -I "$WATCH" "$SMALL" true
  [ "$status" -eq 3 ]
}

@test "guard: events that the kernel dropped are an error" {
  # The guard is stopped while more changes happen than the kernel keeps.
  local most; most="$(cat /proc/sys/fs/inotify/max_queued_events)"
  [ "$most" -le 100000 ] || skip "this kernel keeps $most events"  # lint-pack:allow-skip
  printf 'flood*\tmade by the test\n' > "$TEST_TMP/allow"; ALLOW="$TEST_TMP/allow"
  _watch "kill -STOP \$PPID; python3 -I -c '
import os
for n in range($most):
    name = \"flood%d\" % (n % 2)
    os.close(os.open(name, os.O_CREAT | os.O_WRONLY)); os.unlink(name)
'; kill -CONT \$PPID"
  [ "$status" -eq 3 ] || { echo "exit $status"; echo "$output" | tail -5; false; }
  [[ "$output" == *"the kernel dropped events"* ]]
}

@test "guard: in CI a change is an error of the run, and a name cannot add a line" {
  export GITHUB_ACTIONS=true
  _watch 'touch "a%b
::warning::made up"'
  [ "$status" -eq 1 ]
  [[ "$output" == *"::error title=A test changed the checkout::'a%25b"* ]] || { echo "$output"; false; }
  ! grep -q '^::warning::' <<< "$output" || false
}

@test "guard: a signal reaches the command" {
  # shellcheck disable=SC2016
  python3 -I "$WATCH" "$SMALL" -- bash -c 'trap "echo got > \"$1\"; exit 9" TERM; echo up > "$1"; while :; do sleep 0.1; done' _ "$TEST_TMP/signal" 3>&- &
  local guard=$! n
  for n in $(seq 50); do [ -s "$TEST_TMP/signal" ] && break; sleep 0.1; done
  kill -TERM "$guard"
  for n in $(seq 50); do kill -0 "$guard" 2>/dev/null || break; sleep 0.1; done
  # A guard that keeps the signal to itself is ended with its command.
  pkill -KILL -P "$guard" || true
  local rc=0; wait "$guard" || rc=$?
  [ "$rc" -eq 9 ]
  [ "$(cat "$TEST_TMP/signal")" = got ]
}
