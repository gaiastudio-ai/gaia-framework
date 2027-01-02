#!/usr/bin/env bats

# phase-parallel-orchestrator-admission-cleanup.bats — the orchestrator exports
# the resolved session directory to the dispatch library, and a failed
# admission removes only a worktree it created itself and that holds no
# uncommitted work.
#
# Real orchestrator, real git repos, real sprint yaml. Spawn failures are
# forced by overriding the dispatch loader; the session-path tests use the
# real dispatch library.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH
  unset GAIA_SESSION_DIR PPO_SESSION GAIA_SESSION_TRANSCRIPT GAIA_PROVENANCE_LOG
  # Inherited, these would send the commits of the fixture into another
  # repository, and the claims of a run into another sprint's resource ledger.
  local v
  for v in $(git rev-parse --local-env-vars) GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_NAMESPACE \
    GIT_CEILING_DIRECTORIES GAIA_STATE_DIR ${!GAIA_LEDGER_@}; do
    unset "$v"
  done
  common_setup
  PLUGIN_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCRIPTS="$PLUGIN_ROOT/scripts"
  ORCH="$SCRIPTS/phase-parallel-orchestrator.sh"
  # Physical path: git reports worktree paths resolved, so the fixture must
  # not sit behind a symlinked temp dir.
  FX="$(cd "$TEST_TMP" && pwd -P)"
  mkdir -p "$FX/home" "$FX/tmp" "$FX/proj/.gaia/state"
  export HOME="$FX/home" TMPDIR="$FX/tmp" PROJECT_ROOT="$FX/proj" CLAUDE_PROJECT_ROOT="$FX/proj"
  export GAIA_PARALLEL_EXECUTION=1 GAIA_WORKTREE_MODE=1 GAIA_MODE_B_SUBSTRATE=available
  export GAIA_WORKTREE_PRUNE_ON_CREATE=0
  for v in HOME TMPDIR PROJECT_ROOT; do
    case "${!v}" in /?*) ;; *) printf '%s is not absolute\n' "$v" >&2; return 1 ;; esac
  done
  _provide_flock
}

teardown() {
  common_teardown
}

# _mk_repo <dir> — a repo with one commit and a bare remote; prints its path.
_mk_repo() {
  local dir="$1"
  mkdir -p "$dir"
  git -C "$dir" init -q -b staging .
  git -C "$dir" config user.email "test@example.invalid"
  git -C "$dir" config user.name "Test User"
  printf '.gaia/\n' > "$dir/.gitignore"
  printf 'seed\n' > "$dir/seed.txt"
  git -C "$dir" add .gitignore seed.txt
  git -C "$dir" commit -qm "initial commit"
  git init -q --bare "${dir}-remote.git"
  git -C "$dir" remote add origin "${dir}-remote.git"
  git -C "$dir" push -q -u origin HEAD
  printf '%s' "$dir"
}

# _mk_yaml <path> <KEY:PHASE:TITLE>... — a sprint yaml; prints its path.
_mk_yaml() {
  local out="$1" spec key phase title
  shift
  {
    printf 'sprint_id: test-sprint\nstatus: active\ntotal_points: 0\ngoals: []\nitems:\n'
    for spec in "$@"; do
      key="${spec%%:*}"; spec="${spec#*:}"; phase="${spec%%:*}"; title="${spec#*:}"
      printf "  - key: %s\n    title: '%s'\n    status: ready-for-dev\n" "$key" "$title"
      printf '    points: 1\n    risk_level: low\n    phase: %s\n' "$phase"
    done
  } > "$out"
  printf '%s' "$out"
}

# _provide_flock — parallel mode refuses to start without a flock command, and
# macOS ships none. The real one is used when there is one; otherwise a stand-in
# that always succeeds. Every test admits from one process at a time, so nothing
# competes for the lock, and no test has to be skipped. But with the stand-in no
# test here notices a fault in the locking itself, such as a lock that is never
# released: only a run with the real flock (Linux) does.
_provide_flock() {
  command -v flock >/dev/null 2>&1 && return 0
  mkdir -p "$FX/flock-bin"
  printf '#!/bin/sh\nexit 0\n' > "$FX/flock-bin/flock"
  chmod +x "$FX/flock-bin/flock"
  export PATH="$FX/flock-bin:$PATH"
}

# _provide_timeout — the run starts a dispatch hook through the timeout command.
# macOS ships none, and the hook would then fail before it starts. The real one
# is used when there is one; otherwise a stand-in without a limit, so a test that
# needs it must end its hook itself. The stand-in opens no process group of its
# own: only a run with the real one shows that the whole group is stopped.
_provide_timeout() {
  command -v timeout >/dev/null 2>&1 && return 0
  mkdir -p "$FX/timeout-bin"
  printf '#!/bin/sh\nshift\nexec "$@"\n' > "$FX/timeout-bin/timeout"
  chmod +x "$FX/timeout-bin/timeout"
  export PATH="$FX/timeout-bin:$PATH"
}

# _path_without <command> — print a folder with every other command of PATH.
_path_without() {
  local farm="$FX/no-$1" dir
  mkdir -p "$farm"
  while IFS= read -r -d : dir; do
    case "$dir" in /*) ln -s "$dir"/* "$farm/" 2>/dev/null || true ;; esac
  done <<<"$PATH:"
  rm -f "$farm/$1"
  printf '%s' "$farm"
}

# _plan_one — plan a sprint of one story without a session variable. Admits
# nothing. Sets SESS to the session dir.
_plan_one() {
  local repo yaml
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"  # lint-pack:allow leaked-identifiers — made-up key
  SESS="$(sed -n 's/^session=//p' <<<"$("$BASH" "$ORCH" plan --repo "$repo" --yaml "$yaml" --slots 2 2>/dev/null)")"
  [ -n "$SESS" ]
}

# _fail_admission <session> <repo> <yaml> [spawn body] — plan, then next with a
# spawn that fails with an unclassified code (after running the optional body).
_fail_admission() {
  local sess="$1" repo="$2" yaml="$3" body="${4:-:}"
  GAIA_SESSION_DIR="$sess" "$BASH" -c "
    . '$ORCH'
    _ppo_load_dispatch_lib() {
      spawn_teammate() { $body; return 42; }
      return 0
    }
    ppo_plan --repo '$repo' --yaml '$yaml' --slots 2 >/dev/null && ppo_next
  " 2>&1
}

_has()   { [[ "$1" == *"$2"* ]] || { printf 'expected %s in:\n%s\n' "$2" "$1" >&2; return 1; }; }
_hasnt() { [[ "$1" != *"$2"* ]] || { printf 'unexpected %s in:\n%s\n' "$2" "$1" >&2; return 1; }; }

# _locked <repo> <worktree> — git lists this very worktree as locked. The record
# of a worktree ends with an empty line; "locked" is a line of its own in it.
_locked() {
  git -C "$1" worktree list --porcelain | WT="worktree $2" awk '
    $0 == ENVIRON["WT"] { mine = 1; next }
    $0 == "" { mine = 0 }
    mine && /^locked( |$)/ { found = 1 }
    END { exit !found }'
}

# ---------------------------------------------------------------------------
# Session directory export
# ---------------------------------------------------------------------------

@test "loading the dispatch library exports the breadcrumb session dir to child processes" {
  local sess="$FX/sess-bc" seen
  mkdir -p "$sess"
  printf '%s' "$sess" > "$TMPDIR/.gaia-ppo-active"
  seen="$("$BASH" -c ". '$ORCH'; _ppo_load_dispatch_lib >/dev/null 2>&1; \"$BASH\" -c 'printf %s \"\${GAIA_SESSION_DIR:-UNSET}\"'")"
  [ "$seen" = "$sess" ] || { printf 'child saw %s, want %s\n' "$seen" "$sess" >&2; return 1; }
}

@test "next without a session variable dispatches through the real library and registers under the session dir" {
  local repo yaml out sess
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"
  out="$("$BASH" "$ORCH" plan --repo "$repo" --yaml "$yaml" --slots 2 2>/dev/null)"
  sess="$(sed -n 's/^session=//p' <<<"$out")"
  [ -n "$sess" ]
  out="$("$BASH" "$ORCH" next 2>&1)"
  _hasnt "$out" "event=admission_failure"
  _has "$out" "dispatch story=E900-S1"
  [ -f "$sess/registry/tm-bash-dev-E900-S1" ] \
    || { printf 'no registry entry under %s:\n' "$sess" >&2; ls -la "$sess/registry" >&2; return 1; }
}

@test "record without a session variable finishes: outcome recorded, teammate shut down" {
  local repo yaml out sess rc=0
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature" "E900-S2:1:Beta feature")"
  sess="$(sed -n 's/^session=//p' <<<"$("$BASH" "$ORCH" plan --repo "$repo" --yaml "$yaml" --slots 2 2>/dev/null)")"
  [ -n "$sess" ]
  # Admit with the path given, then record without it.
  out="$(GAIA_SESSION_DIR="$sess" "$BASH" "$ORCH" next 2>&1)"
  _has "$out" "dispatch story=E900-S1"
  _has "$out" "dispatch story=E900-S2"
  [ -f "$sess/registry/tm-bash-dev-E900-S1" ]

  out="$("$BASH" "$ORCH" record E900-S1 done 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || { printf 'record done rc=%s:\n%s\n' "$rc" "$out" >&2; return 1; }
  _has "$out" "event=story_complete story=E900-S1 phase=1 outcome=done"
  [ ! -f "$sess/registry/tm-bash-dev-E900-S1" ]

  rc=0
  out="$("$BASH" "$ORCH" record E900-S2 failed 2>&1)" || rc=$?
  [ "$rc" -eq 0 ] || { printf 'record failed rc=%s:\n%s\n' "$rc" "$out" >&2; return 1; }
  [ ! -f "$sess/registry/tm-bash-dev-E900-S2" ]

  out="$("$BASH" "$ORCH" status 2>&1)"
  _hasnt "$out" "running story=E900-S1"
  _hasnt "$out" "running story=E900-S2"
}

@test "a re-queue without a session variable shuts the teammate down and the story runs again" {
  local out rc=0
  _plan_one
  _has "$(GAIA_SESSION_DIR="$SESS" "$BASH" "$ORCH" next 2>&1)" "dispatch story=E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  [ -f "$SESS/registry/tm-bash-dev-E900-S1" ]  # lint-pack:allow leaked-identifiers — made-up key

  out="$("$BASH" -c '. "$1"; _ppo_requeue E900-S1; echo finished' _ "$ORCH" 2>&1)" || rc=$?  # lint-pack:allow leaked-identifiers — made-up key
  [ "$rc" -eq 0 ] || { printf 're-queue rc=%s:\n%s\n' "$rc" "$out" >&2; return 1; }
  _has "$out" "finished"
  [ ! -f "$SESS/registry/tm-bash-dev-E900-S1" ]  # lint-pack:allow leaked-identifiers — made-up key
  _hasnt "$("$BASH" "$ORCH" status 2>&1)" "running story=E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  _has "$("$BASH" "$ORCH" next 2>&1)" "dispatch story=E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
}

@test "the exit trap without a session variable shuts the live teammate down and finishes" {
  local out
  _plan_one
  # One process, as in a real run: the trap only shuts down its own teammates.
  out="$("$BASH" -c '
    . "$1"
    GAIA_SESSION_DIR="$2"; ppo_next
    unset GAIA_SESSION_DIR
    [ ! -f "$2/registry/tm-bash-dev-E900-S1" ] || echo registered  # lint-pack:allow leaked-identifiers — made-up key
    trap "ppo_shutdown_live_teammates; echo trap finished" EXIT
    exit 0
  ' _ "$ORCH" "$SESS" 2>&1)" || true
  _has "$out" "registered"
  _has "$out" "trap finished"
  [ ! -f "$SESS/registry/tm-bash-dev-E900-S1" ] || {  # lint-pack:allow leaked-identifiers — made-up key
    printf 'teammate still registered:\n%s\n' "$out" >&2; return 1; }
}

@test "the real run without a session variable shuts its live teammate down when it ends" {
  local repo yaml out sess farm path rc
  repo="$(_mk_repo "$FX/repo")"
  farm="$(_path_without ps)"
  [ -x "$farm/git" ] && [ ! -e "$farm/ps" ]
  # Without a dispatch hook run admits once and returns; its own exit trap acts.
  # The second time there is no ps command, as in a small container.
  for path in "$PATH" "$farm"; do
    yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"  # lint-pack:allow leaked-identifiers — made-up key
    rc=0
    out="$(PATH="$path" "$BASH" "$ORCH" run --repo "$repo" --yaml "$yaml" --slots 2 2>&1)" || rc=$?
    [ "$rc" -eq 0 ] || { printf 'run rc=%s, PATH=%s:\n%s\n' "$rc" "$path" "$out" >&2; return 1; }
    _has "$out" "dispatch story=E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
    sess="$(sed -n 's/^session=//p' <<<"$out")"
    [ -d "$sess/registry" ] || { printf 'no registry folder under "%s":\n%s\n' "$sess" "$out" >&2; return 1; }
    [ -z "$(find "$sess/registry" -type f)" ] || {
      printf 'still registered, PATH=%s:\n%s\n' "$path" "$out" >&2; find "$sess/registry" -type f >&2; return 1; }
  done
}

# _run_with_failing <functions> <command>... — one real run without a session
# variable in which the named commands fail while one of the functions (names
# with a | between them) is active. Sets OUT, RC and SESS.
_run_with_failing() {
  local where="$1" repo yaml c
  shift
  {
    printf '_fails() { case " ${FUNCNAME[*]} " in\n'
    printf '  *" %s "*) printf "%%s\\n" "$1" >> "%s/failed"; return 0 ;;\n' "${where//|/ \"*|*\" }" "$FX"
    printf '  esac; return 1; }\n'
    for c in "$@"; do printf '%s() { if _fails %s; then return 1; fi; command %s "$@"; }\n' "$c" "$c" "$c"; done
  } > "$FX/failing.sh"
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "K1:1:Alpha feature")"
  RC=0
  OUT="$(BASH_ENV="$FX/failing.sh" "$BASH" "$ORCH" run --repo "$repo" --yaml "$yaml" --slots 2 2>&1)" || RC=$?
  _has "$OUT" "dispatch story=K1"
  [ -s "$FX/failed" ] || { printf 'no command failed, the test proves nothing\n' >&2; return 1; }
  SESS="$(sed -n 's/^session=//p' <<<"$OUT")"
  [ -d "$SESS/registry" ]
}

@test "helper commands that fail while the real run ends do not leave its teammate registered" {
  _run_with_failing "_ppo_run_kill_children|ppo_shutdown_live_teammates" cat tr wc sed basename head
  [ ! -e "$SESS/registry/tm-bash-dev-K1" ] || {
    printf 'still registered, rc=%s, failed: %s\n%s\n' "$RC" "$(sort "$FX/failed" | uniq -c)" "$OUT" >&2; return 1; }
  [ "$RC" -eq 0 ]
}

@test "a teammate that the end of the run could not shut down is named" {
  _run_with_failing "shutdown_teammate" rm
  [ -f "$SESS/registry/tm-bash-dev-K1" ]
  _has "$OUT" "event=teammate_left handle=tm-bash-dev-K1"
}

@test "a teammate whose record could not be written is named" {
  _run_with_failing "_ppo_handle_track" mkdir
  _has "$OUT" "event=teammate_untracked handle=tm-bash-dev-K1"
}

@test "a run stopped by INT or TERM while a hook works ends with 0 and leaves no teammate" {
  local repo yaml sig
  _provide_timeout
  repo="$(_mk_repo "$FX/repo")"
  printf '#!/bin/sh\n: > "%s/working"\nexec sleep 60\n' "$FX" > "$FX/hook.sh"
  chmod +x "$FX/hook.sh"
  export GAIA_PPO_DISPATCH_CMD="$FX/hook.sh" GAIA_PPO_ALLOW_DISPATCH_CMD=1
  for sig in INT TERM; do
    yaml="$(_mk_yaml "$FX/sprint.yaml" "K1:1:Alpha feature")"
    rm -f "$FX/working"
    # Job control: without it a background process ignores INT from its start.
    # The file descriptor of bats is closed, so nothing left over can hold it.
    GAIA_SESSION_DIR="$FX/sess-$sig" "$BASH" -c '
      set -m
      "$BASH" "$1" run --repo "$2" --yaml "$3" --slots 2 > "$4/out" 2>&1 & pid=$!
      n=0
      until [ -f "$4/working" ] || [ "$n" -ge 200 ] || ! kill -0 "$pid" 2>/dev/null; do sleep 0.1; n=$((n + 1)); done
      [ -f "$4/working" ] && ls "$6/registry" > "$4/before"
      kill -"$5" "$pid"
      rc=0; wait "$pid" || rc=$?
      echo "$rc" > "$4/rc"
    ' _ "$ORCH" "$repo" "$yaml" "$FX" "$sig" "$FX/sess-$sig" 3>&-
    [ -s "$FX/before" ] || { printf '%s: the hook never worked\n%s\n' "$sig" "$(cat "$FX/out")" >&2; return 1; }
    _has "$(cat "$FX/before")" "tm-bash-dev-K1"
    [ "$(cat "$FX/rc")" = 0 ] || { printf '%s: rc=%s\n%s\n' "$sig" "$(cat "$FX/rc")" "$(cat "$FX/out")" >&2; return 1; }
    [ ! -e "$FX/sess-$sig/registry/tm-bash-dev-K1" ] || { printf '%s: still registered\n%s\n' "$sig" "$(cat "$FX/out")" >&2; return 1; }
    rm -f "$FX/before" "$FX/rc"
  done
}

# ---------------------------------------------------------------------------
# Admission-failure cleanup
# ---------------------------------------------------------------------------

@test "admission failure leaves a pre-existing locked worktree and a sibling's worktree untouched" {
  local repo yaml out wt sib before_wt before_sib
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature" "E900-S2:1:Beta feature")"
  wt="$FX/.gaia-worktrees/E900-S1"
  sib="$FX/.gaia-worktrees/E900-S2"
  git -C "$repo" worktree add -q "$wt" -b feat/E900-S1-alpha-feature
  git -C "$repo" worktree add -q "$sib" -b feat/E900-S2-beta-feature
  printf 'kept\n' > "$wt/work.txt"; git -C "$wt" add work.txt; git -C "$wt" commit -qm work
  printf 'changed\n' > "$wt/seed.txt"; printf 'draft\n' > "$wt/draft.txt"
  git -C "$repo" worktree lock "$wt"
  _locked "$repo" "$wt"
  ! _locked "$repo" "$sib" || { printf 'the check calls an unlocked worktree locked\n' >&2; return 1; }
  before_wt="$(git -C "$wt" rev-parse HEAD)"; before_sib="$(git -C "$sib" rev-parse HEAD)"

  out="$(_fail_admission "$FX/sess" "$repo" "$yaml")"
  _has "$out" "event=admission_failure story=E900-S1"
  [ -f "$wt/work.txt" ] || { printf 'pre-existing worktree was removed:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_preexisting story=E900-S1 path=$wt reason=no-admission-marker"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before_wt" ]
  # Work that was not committed is still there, in a changed and in a new file.
  [ "$(cat "$wt/seed.txt")" = changed ]
  [ "$(cat "$wt/draft.txt")" = draft ]
  _locked "$repo" "$wt" || { printf 'pre-existing worktree lost its lock\n' >&2; return 1; }
  [ -d "$sib" ] && [ "$(git -C "$sib" rev-parse HEAD)" = "$before_sib" ]
}

@test "a created-by-admission marker left by an earlier run does not let a pre-existing worktree be removed" {
  local repo yaml out wt
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"
  wt="$FX/.gaia-worktrees/E900-S1"
  git -C "$repo" worktree add -q "$wt" -b feat/E900-S1-alpha-feature
  git -C "$repo" worktree lock "$wt"
  mkdir -p "$FX/sess/slots/E900-S1"
  printf '%s\n' "$wt" > "$FX/sess/slots/E900-S1/created-by-admission"

  out="$(_fail_admission "$FX/sess" "$repo" "$yaml")"
  _has "$out" "event=admission_failure story=E900-S1"
  [ -d "$wt" ] || { printf 'pre-existing worktree was removed despite a stale marker:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_preexisting story=E900-S1 path=$wt"
  _locked "$repo" "$wt"
}

@test "a worktree this admission created but that holds uncommitted work is kept and reported" {
  local repo yaml out wt
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"
  wt="$FX/.gaia-worktrees/E900-S1"
  [ ! -e "$wt" ]
  out="$(_fail_admission "$FX/sess" "$repo" "$yaml" "printf 'draft\\n' > '$wt/draft.txt'")"
  _has "$out" "event=admission_failure story=E900-S1"
  [ -f "$wt/draft.txt" ] || { printf 'dirty worktree was removed:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_dirty story=E900-S1 path=$wt"
}

@test "a worktree this admission created is kept when a tracked file is changed, staged or deleted" {
  local repo yaml out wt kind body
  repo="$(_mk_repo "$FX/repo")"
  wt="$FX/.gaia-worktrees/K1"
  for kind in changed staged deleted; do
    case "$kind" in
      changed) body="printf 'work\\n' > '$wt/seed.txt'" ;;
      staged)  body="printf 'work\\n' > '$wt/seed.txt'; git -C '$wt' add seed.txt" ;;
      deleted) body="rm '$wt/seed.txt'" ;;
    esac
    yaml="$(_mk_yaml "$FX/sprint.yaml" "K1:1:Alpha feature")"
    [ ! -e "$wt" ]
    out="$(_fail_admission "$FX/sess-$kind" "$repo" "$yaml" "$body")"
    _has "$out" "event=admission_failure story=K1"
    [ -d "$wt" ] || { printf '%s: worktree was removed:\n%s\n' "$kind" "$out" >&2; return 1; }
    [ -n "$(git -C "$wt" status --porcelain)" ]
    _has "$out" "event=worktree_preserved_dirty story=K1 path=$wt"
    git -C "$repo" worktree unlock "$wt"
    git -C "$repo" worktree remove --force "$wt"
  done
}

@test "untracked work is kept also when the git settings hide untracked files" {
  local repo yaml out wt
  repo="$(_mk_repo "$FX/repo")"
  git -C "$repo" config status.showUntrackedFiles no
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"  # lint-pack:allow leaked-identifiers — made-up key
  wt="$FX/.gaia-worktrees/E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  out="$(_fail_admission "$FX/sess" "$repo" "$yaml" "printf 'draft\\n' > '$wt/draft.txt'")"
  [ -f "$wt/draft.txt" ] || { printf 'hidden untracked work was removed:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_dirty story=E900-S1 path=$wt"  # lint-pack:allow leaked-identifiers — made-up key
  # The report at the end names it too.
  out="$("$BASH" -c '. "$1"; ppo_report_preserved "$2"' _ "$ORCH" "$repo" 2>&1)"
  _has "$out" "preserved worktree: $wt"

  # The same work on a leftover branch that plan cleans up.
  wt="$FX/.gaia-worktrees/E900-S2"  # lint-pack:allow leaked-identifiers — made-up key
  git -C "$repo" worktree add -q "$wt" -b feat/E900-S2-slug  # lint-pack:allow leaked-identifiers — made-up key
  printf 'draft\n' > "$wt/draft.txt"
  out="$(GAIA_SESSION_DIR="$FX/sess2" "$BASH" "$ORCH" plan --repo "$repo" --yaml "$yaml" --slots 2 2>&1)"
  [ -f "$wt/draft.txt" ] || { printf 'plan removed hidden untracked work:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_dirty branch=feat/E900-S2-slug path=$wt"  # lint-pack:allow leaked-identifiers — made-up key
}

@test "a created worktree whose status cannot be read is kept and reported" {
  local repo yaml out wt
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"  # lint-pack:allow leaked-identifiers — made-up key
  wt="$FX/.gaia-worktrees/E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  out="$(_fail_admission "$FX/sess" "$repo" "$yaml" "printf 'gitdir: $FX/gone\\n' > '$wt/.git'")"
  _has "$out" "event=admission_failure story=E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  [ -f "$wt/seed.txt" ] || { printf 'unreadable worktree was removed:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_dirty story=E900-S1 path=$wt"  # lint-pack:allow leaked-identifiers — made-up key
}

@test "a clean worktree this admission created is still removed, and the session dir survives" {
  local repo yaml out wt sess="$FX/sess"
  # The script makes the folders again right after the cleanup; only a file of
  # an earlier moment shows that they were never away.
  # plan empties ppo itself, so that file is written during the admission.
  mkdir -p "$sess"
  printf 'kept\n' > "$sess/keep.txt"
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"
  wt="$FX/.gaia-worktrees/E900-S1"
  out="$(_fail_admission "$sess" "$repo" "$yaml" "printf 'kept\\n' > '$sess/ppo/keep.txt'")"
  _has "$out" "event=admission_failure story=E900-S1"
  _hasnt "$out" "worktree_preserved"
  [ ! -e "$wt" ] || { printf 'created worktree not removed:\n%s\n' "$out" >&2; return 1; }
  [ "$(cat "$sess/keep.txt")" = kept ] || { printf 'the session folder was removed or emptied:\n%s\n' "$out" >&2; return 1; }
  [ "$(cat "$sess/ppo/keep.txt")" = kept ] || { printf 'the folder ppo was removed or emptied:\n%s\n' "$out" >&2; return 1; }
  [ ! -e "$sess/slots/E900-S1" ]
}

@test "plan keeps a bogus-slug worktree that holds uncommitted work" {
  local repo yaml out wt
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"
  wt="$FX/.gaia-worktrees/E900-S1"
  git -C "$repo" worktree add -q "$wt" -b feat/E900-S1-slug
  printf 'draft\n' > "$wt/draft.txt"
  out="$(GAIA_SESSION_DIR="$FX/sess" "$BASH" "$ORCH" plan --repo "$repo" --yaml "$yaml" --slots 2 2>&1)"
  [ -f "$wt/draft.txt" ] || { printf 'dirty bogus-slug worktree removed:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_dirty branch=feat/E900-S1-slug path=$wt"
}

@test "without flock the run is sequential and existing worktrees stay untouched" {
  local repo yaml out wt farm rc=0
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"  # lint-pack:allow leaked-identifiers — made-up key
  wt="$FX/.gaia-worktrees/E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  git -C "$repo" worktree add -q "$wt" -b feat/E900-S1-alpha-feature  # lint-pack:allow leaked-identifiers — made-up key
  git -C "$repo" worktree lock "$wt"
  farm="$(_path_without flock)"
  [ -x "$farm/git" ] && [ ! -e "$farm/flock" ]

  out="$(PATH="$farm" GAIA_SESSION_DIR="$FX/sess" "$BASH" "$ORCH" plan --repo "$repo" --yaml "$yaml" --slots 2 2>&1)"
  _has "$out" "mode=sequential reason=flock-unavailable"
  _has "$out" "event=sequential story=E900-S1"  # lint-pack:allow leaked-identifiers — made-up key
  # next cannot take its lock either and refuses; it must not admit anything.
  out="$(PATH="$farm" GAIA_SESSION_DIR="$FX/sess" "$BASH" "$ORCH" next 2>&1)" || rc=$?
  [ "$rc" -ne 0 ] || { printf 'next did not refuse:\n%s\n' "$out" >&2; return 1; }
  _hasnt "$out" "dispatch story="
  [ -d "$wt" ] && _locked "$repo" "$wt"
}
