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

# _ensure_flock — the admission lock and plan's preflight both need flock.
# Prints a directory that has one: the real binary, or (macOS ships none) a
# minimal python3 stand-in. Returns 1 only when neither is available.
_ensure_flock() {
  if command -v flock >/dev/null 2>&1; then
    dirname "$(command -v flock)"
    return 0
  fi
  command -v python3 >/dev/null 2>&1 || return 1
  local dir="$FX/flock-bin"
  mkdir -p "$dir"
  cat > "$dir/flock" <<'FLOCKSHIM'
#!/usr/bin/env python3
"""Minimal flock(1) stand-in for the descriptor form: flock [-x] [-n] [-u] [-w secs] FD.
Anything else (the command form) exits non-zero, so a caller probing for -w
support falls back to the -n form this does support."""
import sys, fcntl, time
args = sys.argv[1:]
unlock = False; wait = None; fd = None; i = 0
while i < len(args):
    a = args[i]
    if a == "-u": unlock = True
    elif a in ("-x", "-n"): pass
    elif a == "-w": i += 1; wait = float(args[i])
    elif a.isdigit(): fd = int(a)
    else: sys.exit(64)
    i += 1
if fd is None: sys.exit(64)
try:
    if unlock: fcntl.flock(fd, fcntl.LOCK_UN); sys.exit(0)
    deadline = time.monotonic() + (wait if wait else 0)
    while True:
        try: fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); sys.exit(0)
        except BlockingIOError: pass
        if time.monotonic() >= deadline: sys.exit(1)
        time.sleep(0.05)
except OSError: sys.exit(1)
FLOCKSHIM
  chmod +x "$dir/flock"
  printf '%s' "$dir"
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
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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

# ---------------------------------------------------------------------------
# Admission-failure cleanup
# ---------------------------------------------------------------------------

@test "admission failure leaves a pre-existing locked worktree and a sibling's worktree untouched" {
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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
  local flock_dir; flock_dir="$(_ensure_flock)" || skip "no flock and no python3 to provide one"
  export PATH="$flock_dir:$PATH"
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
