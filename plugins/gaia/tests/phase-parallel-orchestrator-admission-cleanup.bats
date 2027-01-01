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
  local v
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
# that always succeeds. That is enough here: every test admits from one process
# at a time, so nothing competes for the lock, and no test has to be skipped.
_provide_flock() {
  command -v flock >/dev/null 2>&1 && return 0
  mkdir -p "$FX/flock-bin"
  printf '#!/bin/sh\nexit 0\n' > "$FX/flock-bin/flock"
  chmod +x "$FX/flock-bin/flock"
  export PATH="$FX/flock-bin:$PATH"
}

# _path_without_flock — print a folder with every command of PATH but flock.
_path_without_flock() {
  local farm="$FX/no-flock" dir
  mkdir -p "$farm"
  while IFS= read -r -d : dir; do
    case "$dir" in /*) ln -s "$dir"/* "$farm/" 2>/dev/null || true ;; esac
  done <<<"$PATH:"
  rm -f "$farm/flock"
  printf '%s' "$farm"
}

# _admit_one — plan without a session variable, then admit one story with the
# path given. Sets SESS to the session dir.
_admit_one() {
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

_locked() { [[ "$(git -C "$1" worktree list --porcelain)" == *"worktree $2"$'\n'*"locked"* ]]; }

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
  _admit_one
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
  _admit_one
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
  git -C "$repo" worktree lock "$wt"
  before_wt="$(git -C "$wt" rev-parse HEAD)"; before_sib="$(git -C "$sib" rev-parse HEAD)"

  out="$(_fail_admission "$FX/sess" "$repo" "$yaml")"
  _has "$out" "event=admission_failure story=E900-S1"
  [ -f "$wt/work.txt" ] || { printf 'pre-existing worktree was removed:\n%s\n' "$out" >&2; return 1; }
  _has "$out" "event=worktree_preserved_preexisting story=E900-S1 path=$wt reason=no-admission-marker"
  [ "$(git -C "$wt" rev-parse HEAD)" = "$before_wt" ]
  [ -z "$(git -C "$wt" status --porcelain)" ]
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

@test "a clean worktree this admission created is still removed, and the session dir survives" {
  local repo yaml out wt sess="$FX/sess"
  repo="$(_mk_repo "$FX/repo")"
  yaml="$(_mk_yaml "$FX/sprint.yaml" "E900-S1:1:Alpha feature")"
  wt="$FX/.gaia-worktrees/E900-S1"
  out="$(_fail_admission "$sess" "$repo" "$yaml")"
  _has "$out" "event=admission_failure story=E900-S1"
  _hasnt "$out" "worktree_preserved"
  [ ! -e "$wt" ] || { printf 'created worktree not removed:\n%s\n' "$out" >&2; return 1; }
  [ -d "$sess" ] && [ -d "$sess/ppo" ]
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
  farm="$(_path_without_flock)"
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
