#!/usr/bin/env bats

# phase-parallel-orchestrator-worktree-removal.bats — what the two clean-ups of
# the orchestrator may delete: only a linked worktree with nothing to lose, and
# only through git. The main repository, a locked worktree, local files and a
# worktree that git refuses to remove all stay and are named.
#
# Real orchestrator, real git, and only repositories made below TEST_TMP.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  local v
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH
  unset GAIA_SESSION_DIR PPO_SESSION GAIA_SESSION_TRANSCRIPT GAIA_PROVENANCE_LOG
  # Inherited, these would aim git at another repository.
  for v in $(git rev-parse --local-env-vars) GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_NAMESPACE \
    GIT_CEILING_DIRECTORIES GAIA_STATE_DIR ${!GAIA_LEDGER_@}; do
    unset "$v"
  done
  common_setup
  ORCH="$(cd "$BATS_TEST_DIRNAME/.." && pwd)/scripts/phase-parallel-orchestrator.sh"
  [ -f "$ORCH" ] || { printf 'script under test is missing: %s\n' "$ORCH" >&2; return 1; }
  FX="$(cd "$TEST_TMP" && pwd -P)"
  case "$FX" in /?*/?*) ;; *) printf 'unsafe fixture folder: %s\n' "$FX" >&2; return 1 ;; esac
  mkdir -p "$FX/home" "$FX/tmp" "$FX/bin" "$FX/proj/.gaia/state"
  export HOME="$FX/home" TMPDIR="$FX/tmp" PROJECT_ROOT="$FX/proj" CLAUDE_PROJECT_ROOT="$FX/proj"
  export GAIA_NO_PROJECT_WALKUP=1 GAIA_WORKTREE_PRUNE_ON_CREATE=0
  export GAIA_PARALLEL_EXECUTION=1 GAIA_WORKTREE_MODE=1 GAIA_MODE_B_SUBSTRATE=available
  # Nothing here runs side by side, so a stand-in is enough where flock is missing.
  command -v flock >/dev/null 2>&1 || { printf '#!/bin/sh\nexit 0\n' > "$FX/bin/flock"; chmod +x "$FX/bin/flock"; }
  export PATH="$FX/bin:$PATH"
  REPO="$FX/repo"
  WT="$FX/.gaia-worktrees/K1"
  YAML="$FX/sprint.yaml"
  printf '%s\n' 'sprint_id: test-sprint' 'status: active' 'total_points: 0' 'goals: []' 'items:' \
    '  - key: K1' "    title: 'Alpha feature'" '    status: ready-for-dev' '    points: 1' \
    '    risk_level: low' '    phase: 1' > "$YAML"
}

teardown() {
  common_teardown
}

# _seed <repo> — identity, one commit, and .env as an ignored file.
_seed() {
  git -C "$1" config user.email "test@example.invalid"
  git -C "$1" config user.name "Test User"
  mkdir -p "$1/sub"
  printf '.env\n' > "$1/.gitignore"
  printf 'seed\n' > "$1/sub/seed.txt"
  git -C "$1" add .gitignore sub/seed.txt
  git -C "$1" commit -qm "initial commit"
}

_mk_repo() {
  git init -q -b "${1:-staging}" "$REPO"
  _seed "$REPO"
}

# _plan [repo] — sets OUT and RC.
_plan() {
  RC=0
  OUT="$(GAIA_SESSION_DIR="$FX/sess" "$BASH" "$ORCH" plan --repo "${1:-$REPO}" --yaml "$YAML" --slots 2 2>&1)" || RC=$?
}

# _fail_admission [body] — plan, then an admission whose spawn runs <body> and
# fails with an unclassified code. Sets OUT.
_fail_admission() {
  OUT="$(GAIA_SESSION_DIR="$FX/sess" "$BASH" -c "
    . '$ORCH'
    _ppo_load_dispatch_lib() {
      spawn_teammate() { ${1:-:}; return 42; }
      return 0
    }
    ppo_plan --repo '$REPO' --yaml '$YAML' --slots 2 >/dev/null && ppo_next
  " 2>&1)" || true
  _has "event=admission_failure story=K1"
}

# _git_refuses — from now on `git worktree remove` fails and says why.
_git_refuses() {
  local real
  real="$(command -v git)"
  printf '%s\n' '#!/bin/sh' \
    'case " $* " in *" worktree remove "*) echo "fatal: made-up refusal" >&2; exit 128 ;; esac' \
    "exec '$real' \"\$@\"" > "$FX/bin/git"
  chmod +x "$FX/bin/git"
}

_has() { [[ "$OUT" == *"$1"* ]] || { printf 'expected %s in:\n%s\n' "$1" "$OUT" >&2; return 1; }; }
_hasnt() { [[ "$OUT" != *"$1"* ]] || { printf 'unexpected %s in:\n%s\n' "$1" "$OUT" >&2; return 1; }; }
_kept() { [ -e "$1" ] || { printf 'deleted: %s\n%s\n' "$1" "$OUT" >&2; return 1; }; }
_lock_of() { git -C "$REPO" worktree list --porcelain | awk -v p="worktree $1" '/^worktree /{on=($0==p)} on && /^locked/'; }

# _main_intact <work tree> <commit>
_main_intact() {
  _kept "$1/sub/seed.txt"
  _kept "$1/.git"
  [ "$(git -C "$1" rev-parse HEAD)" = "$2" ]
  [ -z "$(git -C "$1" status --porcelain)" ]
}

# ---------------------------------------------------------------------------
# The main repository
# ---------------------------------------------------------------------------

@test "plan keeps a clean main repository that is on a branch named slug" {
  local head
  _mk_repo feat/K1-slug
  head="$(git -C "$REPO" rev-parse HEAD)"
  _plan
  _main_intact "$REPO" "$head"
  _has "event=worktree_preserved_main branch=feat/K1-slug path=$REPO"
  [ "$RC" -eq 0 ]
}

@test "plan keeps the main repository when it is named by a folder in it" {
  local head
  _mk_repo feat/K1-slug
  head="$(git -C "$REPO" rev-parse HEAD)"
  _plan "$REPO/sub"
  _main_intact "$REPO" "$head"
  _has "event=worktree_preserved_main branch=feat/K1-slug path=$REPO"
}

@test "plan keeps the main repository when it is named by a symbolic link" {
  local head
  _mk_repo feat/K1-slug
  head="$(git -C "$REPO" rev-parse HEAD)"
  ln -s "$REPO" "$FX/link"
  _plan "$FX/link"
  _main_intact "$REPO" "$head"
  _kept "$FX/link"
  _has "event=worktree_preserved_main branch=feat/K1-slug path=$REPO"
}

@test "plan keeps the git folder of a main repository that has it elsewhere" {
  local head
  git init -q -b feat/K1-slug --separate-git-dir "$FX/store" "$REPO"
  _seed "$REPO"
  head="$(git -C "$REPO" rev-parse HEAD)"
  _plan
  _kept "$FX/store/HEAD"
  _main_intact "$REPO" "$head"
  _has "event=worktree_preserved_main branch=feat/K1-slug path=$FX/store"
}

@test "plan keeps the main repository when it is started from a linked worktree" {
  local head
  _mk_repo feat/K1-slug
  head="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" worktree add -q "$FX/other" -b other
  _plan "$FX/other"
  _main_intact "$REPO" "$head"
  _kept "$FX/other/sub/seed.txt"
}

@test "plan keeps a linked worktree that it was started from" {
  _mk_repo
  git -C "$REPO" worktree add -q "$FX/other" -b feat/K1-slug
  _plan "$FX/other"
  _kept "$FX/other/sub/seed.txt"
  _has "event=worktree_preserved_main branch=feat/K1-slug path=$FX/other"
}

@test "plan keeps a linked worktree that has the main repository inside it" {
  local head outer="$FX/outer"
  _mk_repo
  head="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" worktree add -q "$outer" -b feat/K1-slug
  printf 'inner/\n' >> "$REPO/.git/info/exclude"
  mv "$REPO" "$outer/inner"
  git -C "$outer/inner" worktree repair "$outer" >/dev/null 2>&1
  [ -z "$(git -C "$outer" status --porcelain)" ]
  _plan "$outer/inner"
  _main_intact "$outer/inner" "$head"
  _has "event=worktree_preserved_main branch=feat/K1-slug path=$outer"
}

# ---------------------------------------------------------------------------
# Linked worktrees with something to lose
# ---------------------------------------------------------------------------

@test "plan keeps a linked worktree with a changed file" {
  _mk_repo
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  printf 'changed\n' > "$WT/sub/seed.txt"
  _plan
  [ "$(cat "$WT/sub/seed.txt")" = changed ]
  _has "event=worktree_preserved_dirty branch=feat/K1-slug path=$WT"
}

@test "plan keeps a linked worktree whose only new file is hidden by the git settings" {
  _mk_repo
  git -C "$REPO" config status.showUntrackedFiles no
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  printf 'draft\n' > "$WT/draft.txt"
  _plan
  _kept "$WT/draft.txt"
  _has "event=worktree_preserved_dirty branch=feat/K1-slug path=$WT"
}

@test "plan keeps a linked worktree with an ignored file, also with the git settings that hide it" {
  local mode
  _mk_repo
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  printf 'TOKEN=made-up\n' > "$WT/.env"
  for mode in normal no; do
    git -C "$REPO" config status.showUntrackedFiles "$mode"
    _plan
    _kept "$WT/.env"
    _has "event=worktree_preserved_ignored branch=feat/K1-slug path=$WT"
  done
}

@test "a failed admission keeps the worktree it made when an ignored file is in it" {
  _mk_repo
  _fail_admission "printf 'TOKEN=made-up\\n' > '$WT/.env'"
  _kept "$WT/.env"
  _has "event=worktree_preserved_ignored story=K1 path=$WT"
}

# ---------------------------------------------------------------------------
# Locks
#
# The time in a lock is the present: an old one is cleared by the worktree
# library before the clean-up under test sees it.
# ---------------------------------------------------------------------------

@test "plan keeps a linked worktree that a person locked, and its lock" {
  _mk_repo
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  git -C "$REPO" worktree add -q "$FX/plain" -b feat/K2-slug
  git -C "$REPO" worktree lock --reason "mine, pid 1" "$WT"
  git -C "$REPO" worktree lock "$FX/plain"
  _plan
  _kept "$WT/sub/seed.txt"
  _kept "$FX/plain/sub/seed.txt"
  [ "$(_lock_of "$WT")" = "locked mine, pid 1" ]
  [ "$(_lock_of "$FX/plain")" = "locked" ]
  _has "event=worktree_preserved_locked branch=feat/K1-slug path=$WT"
  _has "event=worktree_preserved_locked branch=feat/K2-slug path=$FX/plain"
}

@test "plan keeps the worktree of a live run and removes that of a run that has ended" {
  local gone now
  now="$(date +%s)"
  _mk_repo
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  git -C "$REPO" worktree add -q "$FX/ended" -b feat/K2-slug
  "$BASH" -c 'exit 0' & gone=$!
  wait "$gone"
  git -C "$REPO" worktree lock --reason "gaia story K1 pid $$ ts 1" "$WT"
  git -C "$REPO" worktree lock --reason "gaia story K2 pid $gone ts $now" "$FX/ended"
  _plan
  _kept "$WT/sub/seed.txt"
  [ "$(_lock_of "$WT")" = "locked gaia story K1 pid $$ ts 1" ]
  _has "event=worktree_preserved_locked branch=feat/K1-slug path=$WT"
  [ ! -e "$FX/ended" ]
}

# ---------------------------------------------------------------------------
# Git refuses
# ---------------------------------------------------------------------------

@test "plan keeps a worktree that git refuses to remove, and sets its lock again" {
  local gone now
  now="$(date +%s)"
  _mk_repo
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  "$BASH" -c 'exit 0' & gone=$!
  wait "$gone"
  git -C "$REPO" worktree lock --reason "gaia story K1 pid $gone ts $now" "$WT"
  _git_refuses
  _plan
  _kept "$WT/sub/seed.txt"
  [ "$(_lock_of "$WT")" = "locked gaia story K1 pid $gone ts $now" ]
  _has "event=worktree_preserved_refused branch=feat/K1-slug path=$WT"
  _has "made-up refusal"
}

@test "a failed admission keeps the worktree that git refuses to remove" {
  _mk_repo
  _git_refuses
  _fail_admission
  _kept "$WT/sub/seed.txt"
  _has "event=worktree_preserved_refused story=K1 path=$WT"
  _has "made-up refusal"
}

@test "the script runs no forced removal of a worktree and no rm -rf of one" {
  local found
  found="$(grep -nE 'worktree remove.*(--force|-f )|rm -[a-zA-Z]*[rR].*(wt|worktree|repo)' "$ORCH" \
    | grep -vE "^[0-9]+:[[:space:]]*(#|printf '  recover with: )" || true)"
  [ -z "$found" ] || { printf 'found:\n%s\n' "$found" >&2; return 1; }
}

# ---------------------------------------------------------------------------
# Nothing to lose
# ---------------------------------------------------------------------------

@test "plan still removes a linked worktree with nothing to lose, and its commits stay" {
  local head
  _mk_repo
  git -C "$REPO" worktree add -q "$WT" -b feat/K1-slug
  printf 'work\n' > "$WT/work.txt"
  git -C "$WT" add work.txt
  git -C "$WT" commit -qm work
  head="$(git -C "$WT" rev-parse HEAD)"
  _plan
  [ ! -e "$WT" ] || { printf 'not removed:\n%s\n' "$OUT" >&2; return 1; }
  _hasnt "worktree_preserved"
  [ "$(git -C "$REPO" rev-parse feat/K1-slug)" = "$head" ]
}

@test "a failed admission still removes the worktree it made when nothing is in it" {
  _mk_repo
  _fail_admission
  [ ! -e "$WT" ] || { printf 'not removed:\n%s\n' "$OUT" >&2; return 1; }
  _hasnt "worktree_preserved"
}
