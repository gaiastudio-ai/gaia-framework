#!/usr/bin/env bats
# concurrent-sprint-drift.bats — runtime touch-set drift detection tests
#
# Tests drift-detect.sh: drift halt, absent/tampered checkpoint, non-git
# workspace, wildcard refuse, path mapping, sanitizer denylist, base
# fallback, and warm-cache performance.

# shellcheck disable=SC2030,SC2031

load 'test_helper.bash'

setup() {
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH

  TEST_DIR="$(mktemp -d)"
  STATE_DIR="$TEST_DIR/.gaia/state"
  IMPL_DIR="$TEST_DIR/.gaia/artifacts/implementation-artifacts"
  CONFIG_DIR="$TEST_DIR/.gaia/config"
  PLANNING_DIR="$TEST_DIR/.gaia/artifacts/planning-artifacts"
  SHARDS_DIR="$PLANNING_DIR/epics"
  mkdir -p "$STATE_DIR" "$IMPL_DIR" "$CONFIG_DIR" "$PLANNING_DIR" "$SHARDS_DIR"

  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-test"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
ci_cd:
  promotion_chain:
    - branch: staging
stacks:
  - name: bash
    path: "."
YAML

  cat > "$PLANNING_DIR/epics-and-stories.md" <<'MD'
# Epics and Stories

## E900 — Test Alpha

## E901 — Test Beta
MD

  printf 'sprint-900 %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$STATE_DIR/.sprint-migration-complete"

  # Create a test git repo.
  GIT_DIR="$TEST_DIR/gaia-public"
  mkdir -p "$GIT_DIR/plugins/gaia/scripts/lib"
  (
    cd "$GIT_DIR"
    git init -q
    git config user.email "test@test.local"
    git config user.name "Test"
    git checkout -q -b staging
    echo '# sprint-state' > plugins/gaia/scripts/sprint-state.sh
    echo '# ic' > plugins/gaia/scripts/independence-check.sh
    echo '# resolve' > plugins/gaia/scripts/resolve-config.sh
    echo '# lifecycle' > plugins/gaia/scripts/lifecycle-event.sh
    git add -A
    git commit -q -m "initial"
    # Create origin refs so base-branch fallback works when the script
    # cannot read the config key (before the branch-key fix lands).
    git update-ref refs/remotes/origin/staging HEAD
    git update-ref refs/remotes/origin/HEAD HEAD
  )

  export PROJECT_ROOT="$TEST_DIR"
  export PROJECT_PATH="$TEST_DIR"
  export IMPLEMENTATION_ARTIFACTS="$IMPL_DIR"
  export GAIA_SKIP_ORPHAN_SWEEP=1
  export GAIA_SNAPSHOT_HOOK_DISABLE=1

  BATS_TEST_SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
  DRIFT_SCRIPT="$BATS_TEST_SCRIPT_DIR/scripts/drift-detect.sh"
  GATE_SCRIPT="$BATS_TEST_SCRIPT_DIR/scripts/independence-gate.sh"
  IC_SCRIPT="$BATS_TEST_SCRIPT_DIR/scripts/independence-check.sh"
}

teardown() {
  # Force-remove linked worktrees before deleting the test tree.
  if [ -d "${GIT_DIR:-}" ]; then
    (
      cd "$GIT_DIR" 2>/dev/null || exit 0
      git worktree list --porcelain 2>/dev/null | \
        awk '/^worktree / { print substr($0, 10) }' | \
        while IFS= read -r _wt; do
          [ "$_wt" = "$GIT_DIR" ] && continue
          git worktree remove --force "$_wt" 2>/dev/null || true
        done
    ) 2>/dev/null || true
  fi
  rm -rf "$TEST_DIR" 2>/dev/null || true
}

_create_sprint() {
  local sid="$1" status="$2"
  shift 2
  local f="$STATE_DIR/sprint-status-${sid}.yaml"
  {
    printf 'sprint_id: "%s"\nstatus: %s\ntotal_points: 0\ngoals: []\nstories:\n' "$sid" "$status"
  } > "$f"
  local arg
  for arg in "$@"; do
    local key="${arg%%:*}"; local rest="${arg#*:}"; local epic="${rest%%:*}"; local touch="${rest#*:}"
    printf '  - key: "%s"\n    title: "Story %s"\n    status: "in-progress"\n    points: 3\n    risk: "medium"\n' "$key" "$key" >> "$f"
    _mk_drift_story "$key" "$epic" "$touch" "$sid"
  done
}

_mk_drift_story() {
  local key="$1" epic="$2" touch="$3" sprint_id="$4"
  local epic_slug; epic_slug="$(printf '%s' "$epic" | tr '[:upper:]' '[:lower:]')"
  local sd="$IMPL_DIR/epic-${epic_slug}/${key}-test-story"
  mkdir -p "$sd"
  cat > "$sd/story.md" <<STORY
---
template: 'story'
key: "${key}"
epic: "${epic}"
status: in-progress
sprint_id: "${sprint_id}"
priority: "P2"
size: "M"
points: 3
risk: "medium"
predicted_touch_set: ["${touch}"]
depends_on: []
blocks: []
date: "2026-10-19"
author: "Test"
---
# Story: ${key}

## Findings

| # | Type | Severity | Finding | Suggested Action |
|---|------|----------|---------|-----------------|
STORY
}

# Standard two-sprint drift fixture (concurrent mode).
# Sets DRIFT_SF to the first sprint's story file path.
_setup_drift_pair() {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"  # lint-pack:allow leaked-identifiers — synthetic fixture story key
  _create_sprint "sprint-901" "active" "E901-S1:E901:gaia-public/plugins/gaia/scripts/independence-check.sh"  # lint-pack:allow leaked-identifiers — synthetic fixture story key
  DRIFT_SF="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"  # lint-pack:allow leaked-identifiers — synthetic fixture story key
}

# ---- AC2: drift halt from git diff ----

@test "drift halt from git diff: file outside touch-set detected" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  _create_sprint "sprint-901" "active" "E901-S1:E901:gaia-public/plugins/gaia/scripts/independence-check.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  ( cd "$GIT_DIR" && echo '# modified' >> plugins/gaia/scripts/resolve-config.sh )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolve-config"* ]]
}

# ---- AC2: tampered checkpoint does not suppress drift ----

@test "tampered checkpoint does not suppress drift detection" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  local ckpt_dir="$TEST_DIR/.gaia/memory/checkpoints"
  mkdir -p "$ckpt_dir"
  cat > "$ckpt_dir/E900-S1.yaml" <<'CKPT'
files_touched:
  - gaia-public/plugins/gaia/scripts/sprint-state.sh
CKPT
  ( cd "$GIT_DIR" && echo '# modified' >> plugins/gaia/scripts/resolve-config.sh )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolve-config"* ]]
}

# ---- AC2: absent checkpoint does not suppress drift ----

@test "absent checkpoint does not suppress drift detection" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  ( cd "$GIT_DIR" && echo '# untracked' > plugins/gaia/scripts/test-fixture-untracked.txt && git add plugins/gaia/scripts/test-fixture-untracked.txt )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"test-fixture-untracked"* ]]
}

# ---- AC6: non-git workspace drift halt ----

@test "non-git workspace halts drift check fail-closed in concurrent mode" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  _create_sprint "sprint-901" "active" "E901-S1:E901:gaia-public/plugins/gaia/scripts/independence-check.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  local non_git; non_git="$(mktemp -d)"
  run bash -c "cd '$non_git' && bash '$DRIFT_SCRIPT' --story '$sf'"
  rm -rf "$non_git"
  [ "$status" -eq 2 ]
  [[ "$output" == *"drift check unavailable (non-git workspace)"* ]]
}

# ---- AC7: single-sprint mode no drift ----

@test "single-sprint mode: drift detection does not run" {
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "single-sprint"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
stacks:
  - name: bash
    path: "."
YAML
  rm -f "$STATE_DIR"/sprint-status-*.yaml
  _mk_drift_story "E900-S1" "E900" "gaia-public/plugins/gaia/scripts/sprint-state.sh" "sprint-900"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  ( cd "$GIT_DIR" && echo '# outside' >> plugins/gaia/scripts/resolve-config.sh )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -eq 0 ]
}

# ---- AC2: drift base fallback to origin/HEAD ----

@test "drift base fallback to origin/HEAD when promotion_chain unset" {
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-no-pc"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
stacks:
  - name: bash
    path: "."
YAML
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  _create_sprint "sprint-901" "active" "E901-S1:E901:gaia-public/plugins/gaia/scripts/independence-check.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  (
    cd "$GIT_DIR"
    git update-ref refs/remotes/origin/HEAD HEAD
    echo '# outside' >> plugins/gaia/scripts/resolve-config.sh
  )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf' 2>&1"
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolve-config"* ]]
}

# ---- AC2: drift base fail-closed when neither resolves ----

@test "drift base fail-closed when neither promotion_chain nor origin/HEAD resolve" {
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-no-base"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
stacks:
  - name: bash
    path: "."
YAML
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  # Remove origin/HEAD if present.
  ( cd "$GIT_DIR" && git update-ref -d refs/remotes/origin/HEAD 2>/dev/null || true )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -eq 2 ]
}

# ---- AC2: sanitizer denylist fail-closed ----

@test "drift halt reads through sanitizer; denied character fails closed" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  # Inject a backtick into predicted_touch_set (bypassing the writer).
  local tmp_sf="${sf}.tmp"
  sed "s|predicted_touch_set:.*|predicted_touch_set: [\"\`evil\`\"]|" "$sf" > "$tmp_sf"
  mv -f "$tmp_sf" "$sf"
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -eq 2 ]
}

# ---- AC-EC1: generated file drift ----

@test "tracked generated file drift; no exclusion list" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  ( cd "$GIT_DIR" && echo '// generated' > plugins/gaia/scripts/generated-output.js && git add plugins/gaia/scripts/generated-output.js )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"generated-output.js"* ]]
}

# ---- AC-EC6: conflict markers count as modifications ----

@test "conflict markers in git diff treated as modifications for drift" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  (
    cd "$GIT_DIR"
    printf '<<<<<<< HEAD\nlocal\n=======\nremote\n>>>>>>> other\n' >> plugins/gaia/scripts/resolve-config.sh
  )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolve-config"* ]]
}

# ---- AC-EC8: multiple rapid drifts halt independently ----

@test "each drift halts independently; no batch dismiss" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  (
    cd "$GIT_DIR"
    echo '# mod1' >> plugins/gaia/scripts/resolve-config.sh
    echo '# mod2' >> plugins/gaia/scripts/lifecycle-event.sh
    echo '# mod3' > plugins/gaia/scripts/write-checkpoint.sh
    git add plugins/gaia/scripts/write-checkpoint.sh
  )
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$sf'"
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolve-config"* ]]
  [[ "$output" == *"lifecycle-event"* ]]
  [[ "$output" == *"write-checkpoint"* ]]
}

# ---- AC2: wildcard refuse on drift-resolving touch-set update ----

@test "drift-resolving touch-set update with new wildcard covering overlap" {
  # When the wildcard covers another sprint's touch-set, rule (c) blocks.
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  _create_sprint "sprint-901" "active" "E901-S1:E901:gaia-public/plugins/gaia/scripts/independence-check.sh"
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  # The wildcard gaia-public/plugins/gaia/scripts/*.sh covers sprint-901's
  # independence-check.sh — the independence re-check catches this.
  run bash "$GATE_SCRIPT" edit --story "$sf" \
    --set "predicted_touch_set=gaia-public/plugins/gaia/scripts/*.sh"
  [ "$status" -ne 0 ]
}

# ---- worktree path prefix: linked worktrees must use main checkout name ----

@test "linked worktree resolves main checkout name as path prefix" {
  _setup_drift_pair

  # Create a linked worktree under TEST_DIR (cleaned up by teardown).
  local wt_dir="$TEST_DIR/linked-worktree"
  ( cd "$GIT_DIR" && git worktree add -q -b test-branch "$wt_dir" staging )

  # Modify an in-set file in the linked worktree.
  echo '# modified' >> "$wt_dir/plugins/gaia/scripts/sprint-state.sh"

  # Run drift-detect from the linked worktree.
  run bash -c "cd '$wt_dir' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF'"

  # Path prefix must be the main checkout name ("gaia-public"), not the
  # worktree basename.  With the correct prefix the modified file is
  # inside the touch-set, so no drift should be reported.
  [ "$status" -eq 0 ]
}

@test "linked worktree drift reports only files outside predicted touch-set" {
  _setup_drift_pair

  local wt_dir="$TEST_DIR/linked-worktree"
  ( cd "$GIT_DIR" && git worktree add -q -b test-branch "$wt_dir" staging )

  # Modify an in-set file AND an out-of-set file.
  echo '# in-set change' >> "$wt_dir/plugins/gaia/scripts/sprint-state.sh"
  echo '# out-of-set change' >> "$wt_dir/plugins/gaia/scripts/resolve-config.sh"

  run bash -c "cd '$wt_dir' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF'"

  # Drift detected for the out-of-set file.
  [ "$status" -ne 0 ]
  [[ "$output" == *"resolve-config"* ]]
  # The in-set file must NOT appear in drift output (prefix matched correctly).
  [[ "$output" != *"sprint-state"* ]]
}

# ---- base branch resolution: branch key vs legacy target key ----

@test "branch key in promotion chain config used as drift base" {
  _setup_drift_pair

  # Remove origin/HEAD so the ONLY resolution path is the config key.
  ( cd "$GIT_DIR" && git update-ref -d refs/remotes/origin/HEAD 2>/dev/null || true )

  # Base fixture already has "branch: staging"; origin/staging exists.
  ( cd "$GIT_DIR" && echo '# outside' >> plugins/gaia/scripts/resolve-config.sh )

  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF'"

  # Exit 2 means the base branch was unresolvable — the script cannot
  # read the "branch:" key.  Any other non-zero means drift detection ran.
  [ "$status" -ne 2 ]
  [[ "$output" == *"resolve-config"* ]]
}

@test "legacy target key used with deprecation warning when branch key absent" {
  # Override config: target only, no branch key.
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-test"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
ci_cd:
  promotion_chain:
    - target: staging
stacks:
  - name: bash
    path: "."
YAML
  _setup_drift_pair

  # Remove origin/HEAD so only the config key resolves the base.
  ( cd "$GIT_DIR" && git update-ref -d refs/remotes/origin/HEAD 2>/dev/null || true )

  ( cd "$GIT_DIR" && echo '# outside' >> plugins/gaia/scripts/resolve-config.sh )

  # Merge stdout+stderr so the deprecation warning is captured.
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF' 2>&1"

  # Base must resolve via the legacy target key.
  [ "$status" -ne 2 ]
  # A deprecation warning must be emitted when falling back to target.
  [[ "$output" == *"deprecated"* ]] || [[ "$output" == *"DEPRECATION"* ]]
}

@test "branch key takes precedence when both keys present in promotion chain" {
  # Config with both branch and target; branch should win.
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-test"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
ci_cd:
  promotion_chain:
    - branch: staging
      target: nonexistent
stacks:
  - name: bash
    path: "."
YAML
  _setup_drift_pair

  # Remove origin/HEAD so config is the only resolution path.
  ( cd "$GIT_DIR" && git update-ref -d refs/remotes/origin/HEAD 2>/dev/null || true )

  ( cd "$GIT_DIR" && echo '# outside' >> plugins/gaia/scripts/resolve-config.sh )

  # Merge stdout+stderr so we can verify no deprecation warning appears.
  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF' 2>&1"

  # branch: staging should resolve (origin/staging exists); exit 2 means
  # the script read target: nonexistent instead (unresolvable).
  [ "$status" -ne 2 ]
  # No deprecation warning — branch key was present and used.
  [[ "$output" != *"deprecated"* ]]
  [[ "$output" != *"DEPRECATION"* ]]
}

@test "unresolvable branch key does not fall through to target key" {
  # branch: is set but points to a non-existent ref.  The script must
  # NOT fall back to target: — it should proceed to origin/HEAD and
  # then fail-closed.
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-test"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
ci_cd:
  promotion_chain:
    - branch: nonexistent
      target: staging
stacks:
  - name: bash
    path: "."
YAML
  _setup_drift_pair

  ( cd "$GIT_DIR" && git update-ref -d refs/remotes/origin/HEAD 2>/dev/null || true )
  ( cd "$GIT_DIR" && echo '# outside' >> plugins/gaia/scripts/resolve-config.sh )

  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF' 2>&1"

  [ "$status" -eq 2 ]
  [[ "$output" != *"deprecated"* ]]
  [[ "$output" != *"DEPRECATION"* ]]
}

@test "key-like substring in another yaml key does not resolve as branch or target" {
  # "target_branch:" contains "branch:" as a substring.  Anchored key
  # matching must reject it; neither "branch" nor "target" should match.
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "drift-test"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: 2
ci_cd:
  promotion_chain:
    - target_branch: staging
stacks:
  - name: bash
    path: "."
YAML
  _setup_drift_pair

  ( cd "$GIT_DIR" && git update-ref -d refs/remotes/origin/HEAD 2>/dev/null || true )

  run bash -c "cd '$GIT_DIR' && bash '$DRIFT_SCRIPT' --story '$DRIFT_SF'"

  [ "$status" -eq 2 ]
}

# ---- checkout with .git file (separate-git-dir / submodule layout) ----

@test "separate-git-dir checkout uses own folder name as path prefix" {
  # A --separate-git-dir checkout stores .git as a file (gitdir pointer).
  # The common-dir parent is the external git dir, NOT the checkout, so
  # the path prefix must fall back to the toplevel basename.
  local ext_git="$TEST_DIR/ext-git-dir"
  local sep_dir="$TEST_DIR/sep-checkout"
  mkdir -p "$ext_git" "$sep_dir"
  (
    cd "$sep_dir"
    git init -q --separate-git-dir "$ext_git"
    git config user.email "test@test.local"
    git config user.name "Test"
    git checkout -q -b staging
    mkdir -p plugins/gaia/scripts
    echo '# sprint-state' > plugins/gaia/scripts/sprint-state.sh
    echo '# resolve' > plugins/gaia/scripts/resolve-config.sh
    git add -A
    git commit -q -m "initial"
    git update-ref refs/remotes/origin/staging HEAD
    git update-ref refs/remotes/origin/HEAD HEAD
  )

  # Create sprint fixtures with touch paths prefixed by the checkout name.
  _create_sprint "sprint-900" "active" "E900-S1:E900:sep-checkout/plugins/gaia/scripts/sprint-state.sh"  # lint-pack:allow leaked-identifiers — synthetic fixture story key
  _create_sprint "sprint-901" "active" "E901-S1:E901:sep-checkout/plugins/gaia/scripts/resolve-config.sh"  # lint-pack:allow leaked-identifiers — synthetic fixture story key
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"  # lint-pack:allow leaked-identifiers — synthetic fixture story key

  # Modify only the in-set file.
  echo '# modified' >> "$sep_dir/plugins/gaia/scripts/sprint-state.sh"

  run bash -c "cd '$sep_dir' && PROJECT_ROOT='$TEST_DIR' bash '$DRIFT_SCRIPT' --story '$sf'"

  # With a correct prefix ("sep-checkout"), the modified file is in-set
  # and no drift is reported.  A wrong prefix (e.g. the external git
  # dir's parent) would flag every file.
  [ "$status" -eq 0 ]
}

# ---- AC9: warm cache performance (added by user ruling) ----

_perf_now() {
  python3 -c 'import time; print(time.time())' 2>/dev/null || date +%s
}
# Exact comparison, no rounding: 2.18 is over a limit of 2.
_perf_check() {
  awk -v e="$1" -v b="$2" 'BEGIN { exit !(e + 0 <= b + 0) }'
}


# ---- warm cache performance ----

@test "warm re-check within 2 seconds for 3x15 stories with one change" {
  _setup_perf_fixture 15

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # Cold run populates cache.
  local cold_rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null 2>&1 || cold_rc=$?
  [ "$cold_rc" -eq 0 ]

  # Verify cache populated (parse entries + realpath entries).
  local cache_count
  cache_count="$(find "$cache_dir" -type f | wc -l | tr -d ' ')"
  [ "$cache_count" -ge 45 ]

  # Change one story so its entry must be refreshed.
  echo "# changed" >> "$IMPL_DIR/epic-e900/E900-S1-perf/story.md"

  # Timed warm re-check (fd 3 goes to bats TAP output).
  _perf_run_timed 2 bash "$IC_SCRIPT" --candidate sprint-900

  # Changed story's cache entry (line 2) must carry the current cksum.
  local sf="$IMPL_DIR/epic-e900/E900-S1-perf/story.md"
  local current_cksum; current_cksum="$(cksum < "$sf")"
  local cid
  cid="$(printf '%s' "$sf" | md5sum 2>/dev/null | cut -d' ' -f1)"
  [ -z "$cid" ] && cid="$(printf '%s' "$sf" | md5 2>/dev/null)"
  local cached_cksum
  cached_cksum="$(sed -n '2p' "$cache_dir/$cid" 2>/dev/null || echo "MISSING")"
  [ "$cached_cksum" = "$current_cksum" ]

  rm -rf "$cache_dir"
}

@test "same-size edit within same second invalidates cache via content hash" {
  # Reproduction: equal-length sed replacement + touch -t back to original
  # mtime so stat (mtime+size) is byte-identical before and after.
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/plugins/gaia/scripts/sprint-state.sh"
  _create_sprint "sprint-901" "active" "E901-S1:E901:gaia-public/plugins/gaia/scripts/resolve-config.sh"

  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # Cold run fills cache (E900-S1 touches sprint-state.sh — no overlap).
  bash "$IC_SCRIPT" --candidate sprint-900 > /dev/null 2>&1 || true

  # Record original stat and mtime.
  local orig_stat orig_mtime
  orig_stat="$(stat -c '%Y %s' "$sf" 2>/dev/null || stat -f '%m %z' "$sf" 2>/dev/null)"
  orig_mtime="$(stat -c '%Y' "$sf" 2>/dev/null || stat -f '%m' "$sf" 2>/dev/null)"

  # Equal-length replacement: "sprint-state.sh" (15 chars) → "resolve-config" (14 chars + .sh = 17)
  # Use a path that's exactly the same length to keep file size identical.
  # "sprint-state.sh" = 15 bytes; "resolve-config." = 15 bytes (with trailing dot).
  # Actually: sed in-place equal-length replacement.
  # The story has: predicted_touch_set: ["gaia-public/plugins/gaia/scripts/sprint-state.sh"]
  # Replace with:  predicted_touch_set: ["gaia-public/plugins/gaia/scripts/resolve-config.sh"]
  # sprint-state.sh is 15 chars, resolve-config.sh is 17 chars — NOT equal.
  # Use padding: replace "sprint-state.sh" with "resolve-cfg.sh " (15 chars with trailing space).
  # Or: just use sed and then truncate/pad to same size.
  local orig_size
  orig_size="$(wc -c < "$sf" | tr -d ' ')"
  sed 's/sprint-state\.sh/resolve-config.sh/' "$sf" > "${sf}.new"
  # Trim or pad to exact original size.
  local new_size
  new_size="$(wc -c < "${sf}.new" | tr -d ' ')"
  if [ "$new_size" -gt "$orig_size" ]; then
    head -c "$orig_size" "${sf}.new" > "${sf}.trimmed"
    mv -f "${sf}.trimmed" "${sf}.new"
  elif [ "$new_size" -lt "$orig_size" ]; then
    dd if=/dev/zero bs=1 count=$((orig_size - new_size)) 2>/dev/null >> "${sf}.new"
  fi
  mv -f "${sf}.new" "$sf"

  # Restore original mtime so stat matches exactly.
  touch -d "@${orig_mtime}" "$sf" 2>/dev/null || \
    touch -t "$(python3 -c "import datetime; print(datetime.datetime.fromtimestamp(${orig_mtime}).strftime('%Y%m%d%H%M.%S'))" 2>/dev/null || echo '202601010000.00')" "$sf" 2>/dev/null || true

  # Assert stat is identical to original (the pre-filter would pass).
  local new_stat
  new_stat="$(stat -c '%Y %s' "$sf" 2>/dev/null || stat -f '%m %z' "$sf" 2>/dev/null)"
  [ "$new_stat" = "$orig_stat" ]

  # Warm run: content hash must catch the change despite matching stat.
  local rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 > /dev/null 2>&1 || rc=$?
  # The new path overlaps sprint-901 → must FAIL (not false-PASS from stale cache).
  [ "$rc" -ne 0 ]

  rm -rf "$cache_dir"
}

@test "cold re-check within 5 seconds for 3x15 stories" {
  _setup_perf_fixture 15

  _perf_run_timed 5 bash "$IC_SCRIPT" --candidate sprint-900
}

# ---------------------------------------------------------------------------
# Shared performance fixture builder.
# Creates 3 active sprints (900, 901, 902) each with N stories.
# Every story has a unique non-overlapping touch-set file and one
# dependency on a plain key present in the epics file but in no sprint.
# ---------------------------------------------------------------------------
_setup_perf_fixture() {
  local n="$1"
  {
    printf '\n## E902 — Test Gamma\n\n### Stories\n'
    local _s _sn
    for _s in 900 901 902; do
      for _sn in $(seq 1 "$n"); do
        printf '%s\n' "- E990-S${_s}${_sn}: ref target"
      done
    done
  } >> "$PLANNING_DIR/epics-and-stories.md"

  local s snum key sid epic
  for s in 900 901 902; do
    sid="sprint-${s}"; epic="E${s}"
    local epic_slug; epic_slug="$(printf '%s' "$epic" | tr '[:upper:]' '[:lower:]')"
    local f="$STATE_DIR/sprint-status-${sid}.yaml"
    printf 'sprint_id: "%s"\nstatus: active\ntotal_points: 0\ngoals: []\nstories:\n' "$sid" > "$f"
    for snum in $(seq 1 "$n"); do
      key="${epic}-S${snum}"
      printf '  - key: "%s"\n    title: "Story %s"\n    status: "in-progress"\n    points: 3\n    risk: "medium"\n' "$key" "$key" >> "$f"
      local sd="$IMPL_DIR/epic-${epic_slug}/${key}-perf"
      mkdir -p "$sd"
      local dn="dir-${s}-${snum}"
      mkdir -p "$TEST_DIR/gaia-public/plugins/gaia/perf/${dn}"
      touch "$TEST_DIR/gaia-public/plugins/gaia/perf/${dn}/file.sh"
      cat > "$sd/story.md" <<STORY
---
key: "${key}"
epic: "${epic}"
status: in-progress
predicted_touch_set: ["gaia-public/plugins/gaia/perf/${dn}/file.sh"]
depends_on: ["E990-S${s}${snum}"]
blocks: []
---
# Story: ${key}
STORY
    done
  done
}

# ---------------------------------------------------------------------------
# Stand-in wrappers: each logs its name to $STANDIN_LOG and execs the real
# binary. The caller must export STANDIN_LOG before running the check.
# ---------------------------------------------------------------------------
_setup_standins() {
  local dir="$1"
  local tools="awk cksum stat realpath head tail sed grep tr xargs cut sort mv mktemp dirname basename cat find uniq rm md5sum md5 printf wc"
  local tool real
  for tool in $tools; do
    real="$(command -v "$tool" 2>/dev/null)" || continue
    # Skip shell builtins that have no path.
    [ -x "$real" ] || continue
    cat > "$dir/$tool" <<SH
#!/bin/sh
printf '%s\n' "$tool" >> "\$STANDIN_LOG"
exec "$real" "\$@"
SH
    chmod +x "$dir/$tool"
  done
}

# ---------------------------------------------------------------------------
# Timed run helper: runs the check, prints measured time and limit to fd 3,
# then returns 0 (within limit) or 1 (over limit).
# ---------------------------------------------------------------------------
_perf_run_timed() {
  local limit="$1"; shift
  local t0 t1 elapsed rc=0
  t0="$(_perf_now)"
  "$@" >/dev/null 2>&1 || rc=$?
  t1="$(_perf_now)"
  elapsed="$(python3 -c "print($t1-$t0)" 2>/dev/null || echo "$((${t1%%.*} - ${t0%%.*}))")"
  printf '# measured %s s, limit %s s\n' "$elapsed" "$limit" >&3
  if ! _perf_check "$elapsed" "$limit"; then
    return 1
  fi
  return "$rc"
}

# ---------------------------------------------------------------------------
# Shared cache-pair builder: two sprints with one story each.
# Args: path_900 path_901 (default: disjoint).
# ---------------------------------------------------------------------------
_setup_cache_pair() {
  local path_900="${1:-gaia-public/plugins/gaia/perf/dir-900-1/file.sh}"
  local path_901="${2:-gaia-public/plugins/gaia/perf/dir-901-1/file.sh}"
  _create_sprint "sprint-900" "active" "E900-S1:E900:${path_900}"
  _create_sprint "sprint-901" "active" "E901-S1:E901:${path_901}"
  local p
  for p in "$path_900" "$path_901"; do
    mkdir -p "$TEST_DIR/$(dirname "$p")"
    touch "$TEST_DIR/$p"
  done
}

# ---------------------------------------------------------------------------
# Run the check with cache and without; compare stdout, stderr, exit code.
# Sets _CC_RC, _CC_OUT, _CC_ERR for the cached run.
# Prints diagnostics on fd 3 on mismatch and returns 1.
# ---------------------------------------------------------------------------
_run_and_compare_cache() {
  local out_c="$TEST_DIR/cc_out_c" err_c="$TEST_DIR/cc_err_c"
  local out_n="$TEST_DIR/cc_out_n" err_n="$TEST_DIR/cc_err_n"
  local rc_c=0 rc_n=0
  bash "$IC_SCRIPT" "$@" >"$out_c" 2>"$err_c" || rc_c=$?
  GAIA_IC_CACHE_DIR= bash "$IC_SCRIPT" "$@" >"$out_n" 2>"$err_n" || rc_n=$?
  _CC_RC=$rc_c; _CC_OUT="$out_c"; _CC_ERR="$err_c"
  local ok=1
  if [ "$rc_c" -ne "$rc_n" ]; then
    printf '# rc mismatch: cached=%d nocache=%d\n' "$rc_c" "$rc_n" >&3; ok=0
  fi
  if ! diff -q "$out_c" "$out_n" >/dev/null 2>&1; then
    printf '# stdout differs: cached=%s nocache=%s\n' \
      "$(head -1 "$out_c")" "$(head -1 "$out_n")" >&3; ok=0
  fi
  if ! diff -q "$err_c" "$err_n" >/dev/null 2>&1; then
    printf '# stderr differs\n' >&3; ok=0
  fi
  [ "$ok" -eq 1 ]
}

# ---------------------------------------------------------------------------
# Count external programs for one fixture size.
# Args: n mode(cache|nocache) ic_patched standin_dir log_dest
# Verifies exit code 0 and 2 PASS lines. For cache mode, proves cache use.
# ---------------------------------------------------------------------------
_count_programs() {
  local n="$1" mode="$2" ic_patched="$3" standin_dir="$4" log_dest="$5"

  # Reset to base epics file before building the fixture.
  cp "$TEST_DIR/epics-orig.md" "$PLANNING_DIR/epics-and-stories.md"

  _setup_perf_fixture "$n"
  [ -z "${_COUNT_FIXTURE:-}" ] || "$_COUNT_FIXTURE" "$n"

  : > "$log_dest"
  export STANDIN_LOG="$log_dest"
  local out rc=0

  if [ "$mode" = "cache" ]; then
    local cache; cache="$(mktemp -d)"
    # Fill cache; verify exit 0 and 2 PASS lines.
    out="$(GAIA_IC_CACHE_DIR="$cache" bash "$ic_patched" --candidate sprint-900 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ] || [ "$(printf '%s\n' "$out" | grep -c 'PASS')" -lt 2 ]; then
      printf '# cache fill: rc=%d\n' "$rc" >&3; rm -rf "$cache"; return 1
    fi
    # Change one story so exactly one entry is rewritten.
    echo "# changed" >> "$IMPL_DIR/epic-e900/E900-S1-perf/story.md"
    # Set all entries to an old time; a marker file records "now".
    local marker; marker="$(mktemp)"
    touch -t 202001010000.00 "$cache"/*
    : > "$log_dest"
    rc=0
    out="$(GAIA_IC_CACHE_DIR="$cache" PATH="$standin_dir:$PATH" \
      bash "$ic_patched" --candidate sprint-900 2>&1)" || rc=$?
    # Exactly one entry must have a newer mtime than the marker.
    local newer_count
    newer_count="$(find "$cache" -maxdepth 1 -type f -newer "$marker" | wc -l | tr -d ' ')"
    [ "$newer_count" -eq 1 ] || { printf '# expected 1 rewritten entry, got %d\n' "$newer_count" >&3; rm -f "$marker"; rm -rf "$cache"; return 1; }
    rm -f "$marker"
    rm -rf "$cache"
  else
    out="$(PATH="$standin_dir:$PATH" bash "$ic_patched" --candidate sprint-900 2>&1)" || rc=$?
  fi

  # Every counted run must succeed with 2 PASS lines.
  if [ "$rc" -ne 0 ] || [ "$(printf '%s\n' "$out" | grep -c 'PASS')" -lt 2 ]; then
    printf '# counted run: rc=%d\n' "$rc" >&3; return 1
  fi

  # Clean fixture for next size.
  rm -rf "$STATE_DIR"/sprint-status-*.yaml "$IMPL_DIR"/epic-e9* \
         "$TEST_DIR/gaia-public/plugins/gaia/perf"
}

# ---- program count is constant across fixture sizes ----

@test "program count constant with filled cache" {
  local scripts_copy="$TEST_DIR/scripts-copy"
  cp -R "$BATS_TEST_SCRIPT_DIR/scripts" "$scripts_copy"
  sed 's|/usr/bin/grep|grep|g' "$scripts_copy/independence-check.sh" \
    > "$scripts_copy/independence-check.sh.tmp"
  mv "$scripts_copy/independence-check.sh.tmp" "$scripts_copy/independence-check.sh"

  local standin_dir; standin_dir="$(mktemp -d)"
  _setup_standins "$standin_dir"

  cp "$PLANNING_DIR/epics-and-stories.md" "$TEST_DIR/epics-orig.md"

  local log_a="$TEST_DIR/log_a" log_b="$TEST_DIR/log_b"
  _count_programs 2 cache "$scripts_copy/independence-check.sh" "$standin_dir" "$log_a"
  _count_programs 6 cache "$scripts_copy/independence-check.sh" "$standin_dir" "$log_b"

  local count_a; count_a="$(wc -l < "$log_a" | tr -d ' ')"
  local count_b; count_b="$(wc -l < "$log_b" | tr -d ' ')"
  [ "$count_a" -gt 0 ]
  [ "$count_b" -gt 0 ]
  if [ "$count_a" -ne "$count_b" ]; then
    printf '# 6 stories (%d programs):\n' "$count_a" >&3
    sort "$log_a" | uniq -c | sort -rn | head -20 | sed 's/^/#   /' >&3
    printf '# 18 stories (%d programs):\n' "$count_b" >&3
    sort "$log_b" | uniq -c | sort -rn | head -20 | sed 's/^/#   /' >&3
    false
  fi

  rm -rf "$standin_dir"
}

@test "program count constant without cache" {
  local scripts_copy="$TEST_DIR/scripts-copy"
  cp -R "$BATS_TEST_SCRIPT_DIR/scripts" "$scripts_copy"
  sed 's|/usr/bin/grep|grep|g' "$scripts_copy/independence-check.sh" \
    > "$scripts_copy/independence-check.sh.tmp"
  mv "$scripts_copy/independence-check.sh.tmp" "$scripts_copy/independence-check.sh"

  local standin_dir; standin_dir="$(mktemp -d)"
  _setup_standins "$standin_dir"

  cp "$PLANNING_DIR/epics-and-stories.md" "$TEST_DIR/epics-orig.md"

  local log_a="$TEST_DIR/log_a" log_b="$TEST_DIR/log_b"
  _count_programs 2 nocache "$scripts_copy/independence-check.sh" "$standin_dir" "$log_a"
  _count_programs 6 nocache "$scripts_copy/independence-check.sh" "$standin_dir" "$log_b"

  local count_a; count_a="$(wc -l < "$log_a" | tr -d ' ')"
  local count_b; count_b="$(wc -l < "$log_b" | tr -d ' ')"
  [ "$count_a" -gt 0 ]
  [ "$count_b" -gt 0 ]
  if [ "$count_a" -ne "$count_b" ]; then
    printf '# 6 stories (%d programs):\n' "$count_a" >&3
    sort "$log_a" | uniq -c | sort -rn | head -20 | sed 's/^/#   /' >&3
    printf '# 18 stories (%d programs):\n' "$count_b" >&3
    sort "$log_b" | uniq -c | sort -rn | head -20 | sed 's/^/#   /' >&3
    false
  fi

  rm -rf "$standin_dir"
}

# ---- cache: re-pointed symlink gives the right answer ----

@test "re-pointed folder link detected with cache" {
  _create_sprint "sprint-900" "active" \
    "E900-S1:E900:link/file.sh"
  _create_sprint "sprint-901" "active" \
    "E901-S1:E901:gaia-public/plugins/gaia/perf/dir-901-1/file.sh"
  mkdir -p "$TEST_DIR/real-a" \
           "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-901-1"
  touch "$TEST_DIR/real-a/file.sh" \
        "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-901-1/file.sh"
  ln -s real-a "$TEST_DIR/link"
  # Set equal times so stat cannot distinguish the targets.
  touch -t 202301010000.00 "$TEST_DIR/real-a/file.sh" \
        "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-901-1/file.sh"

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # First run: disjoint paths, expect PASS.
  local rc_first=0
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >/dev/null 2>&1 || rc_first=$?
  [ "$rc_first" -eq 0 ]

  # Re-point the link to the other sprint's directory.
  rm "$TEST_DIR/link"
  ln -s gaia-public/plugins/gaia/perf/dir-901-1 "$TEST_DIR/link"

  # With and without cache must agree.
  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 1 ]
  grep -q 'FAIL rule (c)' "$_CC_OUT"

  rm -rf "$cache_dir"
}

# ---- cache: story replaced by another file ----

@test "replaced story detected with cache" {
  _setup_cache_pair
  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # Fill cache (disjoint, PASS).
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >/dev/null 2>&1 || true

  # Replace the story file with one whose touch set overlaps sprint 901.
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  cat > "${sf}.new" <<'STORY'
---
key: "E900-S1"
epic: "E900"
status: in-progress
predicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-901-1/file.sh"]
depends_on: []
blocks: []
---
# Story: E900-S1 replaced
STORY
  mv -f "${sf}.new" "$sf"

  # Cached and uncached must agree.
  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 1 ]
  grep -q 'FAIL rule (c)' "$_CC_OUT"

  rm -rf "$cache_dir"
}

# ---- cache: story file gone ----

@test "removed story detected with cache" {
  _setup_cache_pair
  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >/dev/null 2>&1 || true

  # Remove the story file.
  rm -f "$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"

  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 1 ]
  grep -q 'missing file' "$_CC_OUT"

  rm -rf "$cache_dir"
}

# ---- cache: new story added after cache fill ----

@test "new story detected with cache" {
  _setup_cache_pair
  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >/dev/null 2>&1 || true

  # Add a new story to sprint 900 that overlaps with sprint 901.
  local sf_state="$STATE_DIR/sprint-status-sprint-900.yaml"
  printf '  - key: "E900-S2"\n    title: "Story E900-S2"\n    status: "in-progress"\n    points: 3\n    risk: "medium"\n' >> "$sf_state"
  local sd="$IMPL_DIR/epic-e900/E900-S2-new-story"
  mkdir -p "$sd"
  cat > "$sd/story.md" <<'STORY'
---
key: "E900-S2"
epic: "E900"
status: in-progress
predicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-901-1/file.sh"]
depends_on: []
blocks: []
---
# Story: E900-S2 new overlapping
STORY

  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 1 ]
  grep -q 'FAIL rule (c)' "$_CC_OUT"

  rm -rf "$cache_dir"
}

# ---- cache: damaged entries ----

@test "damaged cache entries re-read correctly" {
  # Fixture: E900-S1 has two paths (one shared, one unique).
  # Correct answer is FAIL rule (c) due to the shared path.
  local f900="$STATE_DIR/sprint-status-sprint-900.yaml"
  printf 'sprint_id: "sprint-900"\nstatus: active\ntotal_points: 0\ngoals: []\nstories:\n' > "$f900"
  printf '  - key: "E900-S1"\n    title: "Story"\n    status: "in-progress"\n    points: 3\n    risk: "medium"\n' >> "$f900"
  local sd900="$IMPL_DIR/epic-e900/E900-S1-test-story"
  mkdir -p "$sd900"
  cat > "$sd900/story.md" <<'STORY'
---
key: "E900-S1"
epic: "E900"
status: in-progress
predicted_touch_set:
  - "gaia-public/plugins/gaia/perf/shared/file.sh"
  - "gaia-public/plugins/gaia/perf/dir-900-only/file.sh"
depends_on: []
blocks: []
---
# Story: E900-S1
STORY
  _create_sprint "sprint-901" "active" \
    "E901-S1:E901:gaia-public/plugins/gaia/perf/shared/file.sh"
  mkdir -p "$TEST_DIR/gaia-public/plugins/gaia/perf/shared" \
           "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-900-only"
  touch "$TEST_DIR/gaia-public/plugins/gaia/perf/shared/file.sh" \
        "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-900-only/file.sh"

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # Fill cache.
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >/dev/null 2>&1 || true

  # Reference no-cache answer.
  local out_ref="$TEST_DIR/dmg_ref" err_ref="$TEST_DIR/dmg_eref"
  local rc_ref=0
  GAIA_IC_CACHE_DIR= bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >"$out_ref" 2>"$err_ref" || rc_ref=$?
  [ "$rc_ref" -eq 1 ]
  grep -q 'FAIL rule (c)' "$out_ref"

  # Find the cache entry for E900-S1.
  local sf="$sd900/story.md"
  local cid
  cid="$(printf '%s' "$sf" | md5sum 2>/dev/null | cut -d' ' -f1)"
  [ -z "$cid" ] && cid="$(printf '%s' "$sf" | md5 2>/dev/null)"
  local entry="$cache_dir/$cid"
  [ -f "$entry" ]
  local orig_entry="$TEST_DIR/dmg_orig"
  cp "$entry" "$orig_entry"

  local damage_type out_dmg err_dmg rc_dmg all_match=1
  for damage_type in cut no_meta wrong_key empty wrong_mark missing_line changed_path changed_type swapped_count old_form; do
    # Restore original entry before each damage.
    cp "$orig_entry" "$entry"

    case "$damage_type" in
      cut)
        # Keep only the first two lines (stat + cksum).
        head -n 2 "$entry" > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      no_meta)
        # Remove the META line (last line).
        sed '$d' "$entry" > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      wrong_key)
        # Replace the story key in data lines.
        sed 's/^E900-S1/E999-S99/g' "$entry" > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      empty)
        : > "$entry"
        ;;
      wrong_mark)
        # Replace line 1 (stat key) with arbitrary text.
        { echo "GARBAGE LINE"; tail -n +2 "$entry"; } > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      missing_line)
        # Remove the overlapping path's data line; keep the unique one.
        grep -v 'shared/file.sh' "$entry" > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      changed_path)
        # Same number of lines and the right story checksum, other path.
        sed 's/shared/sharex/' "$entry" > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      changed_type)
        # The overlapping path is no touch-set line any more.
        awk -F'\t' -v OFS='\t' '/shared/ { $2 = "CS" } { print }' "$entry" > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      swapped_count)
        # A line is gone and the line count says so.
        grep -v 'shared/file.sh' "$entry" | awk 'NR == 1 { $2 = $2 - 1 } { print }' > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
      old_form)
        # The earlier form, without a checksum of the data lines.
        grep -v 'shared/file.sh' "$entry" | awk 'NR == 1 { print "V1 " $2 - 1; next } { print }' > "${entry}.tmp"
        mv "${entry}.tmp" "$entry"
        ;;
    esac

    out_dmg="$TEST_DIR/dmg_out_${damage_type}"
    err_dmg="$TEST_DIR/dmg_err_${damage_type}"
    rc_dmg=0
    bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
      >"$out_dmg" 2>"$err_dmg" || rc_dmg=$?

    # Must match reference: exit code 1, "FAIL rule (c)", and same error output.
    if [ "$rc_dmg" -ne "$rc_ref" ] || ! diff -q "$out_dmg" "$out_ref" >/dev/null 2>&1 \
       || ! diff -q "$err_dmg" "$err_ref" >/dev/null 2>&1; then
      printf '# MISMATCH damage=%s rc=%d expected=%d\n' "$damage_type" "$rc_dmg" "$rc_ref" >&3
      printf '# stdout cached:  %s\n' "$(head -1 "$out_dmg")" >&3
      printf '# stdout nocache: %s\n' "$(head -1 "$out_ref")" >&3
      all_match=0
    fi

    # Entry must be complete after the run.
    if [ -f "$entry" ]; then
      local post_cksum; post_cksum="$(sed -n '2p' "$entry")"
      local post_last; post_last="$(tail -1 "$entry")"
      local expected_cksum; expected_cksum="$(cksum < "$sf")"
      if [ "$post_cksum" != "$expected_cksum" ]; then
        printf '# damage=%s: cksum wrong after run\n' "$damage_type" >&3
        all_match=0
      fi
      if ! grep -q "^E900-S1.*META" <<< "$post_last"; then
        printf '# damage=%s: META line missing after run\n' "$damage_type" >&3
        all_match=0
      fi
    else
      printf '# damage=%s: entry file gone after run\n' "$damage_type" >&3
      all_match=0
    fi
  done

  rm -rf "$cache_dir"
  [ "$all_match" -eq 1 ]
}

# ---- cache: two parallel checks on one cache folder ----

@test "parallel checks on shared cache give correct answers" {
  # E900-S1 path alternates between overlapping and disjoint across rounds.
  _create_sprint "sprint-901" "active" \
    "E901-S1:E901:gaia-public/plugins/gaia/perf/shared/file.sh"
  mkdir -p "$TEST_DIR/gaia-public/plugins/gaia/perf/shared" \
           "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-900-only"
  touch "$TEST_DIR/gaia-public/plugins/gaia/perf/shared/file.sh" \
        "$TEST_DIR/gaia-public/plugins/gaia/perf/dir-900-only/file.sh"

  # Sprint 900 created manually so we can overwrite the story between rounds.
  local f900="$STATE_DIR/sprint-status-sprint-900.yaml"
  printf 'sprint_id: "sprint-900"\nstatus: active\ntotal_points: 0\ngoals: []\nstories:\n' > "$f900"
  printf '  - key: "E900-S1"\n    title: "Story"\n    status: "in-progress"\n    points: 3\n    risk: "medium"\n' >> "$f900"
  local sd900="$IMPL_DIR/epic-e900/E900-S1-test-story"
  mkdir -p "$sd900"
  local sf="$sd900/story.md"

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  local round
  for round in 1 2 3 4; do
    # Alternate: 1,3=overlap 2,4=disjoint.
    case "$round" in
      1|3)
        cat > "$sf" <<'S'
---
key: "E900-S1"
epic: "E900"
status: in-progress
predicted_touch_set: ["gaia-public/plugins/gaia/perf/shared/file.sh"]
depends_on: []
blocks: []
---
# Story: overlap
S
        ;;
      2|4)
        cat > "$sf" <<'S'
---
key: "E900-S1"
epic: "E900"
status: in-progress
predicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-900-only/file.sh"]
depends_on: []
blocks: []
---
# Story: disjoint
S
        ;;
    esac

    # Expected exit code: rounds 1,3=overlap=1; rounds 2,4=disjoint=0.
    local expect_rc=0
    case "$round" in 1|3) expect_rc=1 ;; esac

    # Reference no-cache answer.
    local out_ref="$TEST_DIR/par_ref_${round}" err_ref="$TEST_DIR/par_eref_${round}"
    local rc_ref=0
    GAIA_IC_CACHE_DIR= bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
      >"$out_ref" 2>"$err_ref" || rc_ref=$?
    [ "$rc_ref" -eq "$expect_rc" ]

    # Two parallel cached runs.
    local out_a="$TEST_DIR/par_a_${round}" err_a="$TEST_DIR/par_ea_${round}"
    local out_b="$TEST_DIR/par_b_${round}" err_b="$TEST_DIR/par_eb_${round}"
    bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
      >"$out_a" 2>"$err_a" &
    local pid_a=$!
    bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
      >"$out_b" 2>"$err_b" &
    local pid_b=$!
    local rc_a=0 rc_b=0
    wait "$pid_a" || rc_a=$?
    wait "$pid_b" || rc_b=$?

    # Both must match the reference answer and expected exit code.
    [ "$rc_a" -eq "$expect_rc" ] || {
      printf '# round %d run A: rc=%d expected=%d\n' "$round" "$rc_a" "$expect_rc" >&3; false; }
    diff "$out_a" "$out_ref" || {
      printf '# round %d run A: stdout differs\n' "$round" >&3; false; }
    [ "$rc_b" -eq "$expect_rc" ] || {
      printf '# round %d run B: rc=%d expected=%d\n' "$round" "$rc_b" "$expect_rc" >&3; false; }
    diff "$out_b" "$out_ref" || {
      printf '# round %d run B: stdout differs\n' "$round" >&3; false; }
  done

  # Cache entries for E900-S1 and E901-S1: name each, verify cksum and key.
  local skey sf_path cid_v entry_path
  for skey in E900-S1 E901-S1; do
    case "$skey" in
      E900-S1) sf_path="$sd900/story.md" ;;
      E901-S1) sf_path="$IMPL_DIR/epic-e901/E901-S1-test-story/story.md" ;;
    esac
    cid_v="$(printf '%s' "$sf_path" | md5sum 2>/dev/null | cut -d' ' -f1)"
    [ -z "$cid_v" ] && cid_v="$(printf '%s' "$sf_path" | md5 2>/dev/null)"
    entry_path="$cache_dir/$cid_v"
    [ -f "$entry_path" ] || {
      printf '# entry for %s not found\n' "$skey" >&3; false; }
    # Line 2 must be the cksum of its story file.
    local entry_ck; entry_ck="$(sed -n '2p' "$entry_path")"
    local actual_ck; actual_ck="$(cksum < "$sf_path")"
    [ "$entry_ck" = "$actual_ck" ] || {
      printf '# entry %s: cksum mismatch\n' "$skey" >&3; false; }
    # Last line must be a META line with the right key.
    local entry_last; entry_last="$(tail -1 "$entry_path")"
    grep -q "^${skey}"$'\t'"META"$'\t' <<< "$entry_last" || {
      printf '# entry %s: META line wrong: %s\n' "$skey" "$entry_last" >&3; false; }
  done

  # No staging temp dirs left.
  local leftover
  leftover="$(find "$cache_dir" -name '.ic.*' -type d 2>/dev/null | wc -l | tr -d ' ')"
  [ "$leftover" -eq 0 ]

  # Every non-directory item is a regular file.
  local irregular
  irregular="$(find "$cache_dir" -not -type f -not -type d 2>/dev/null | wc -l | tr -d ' ')"
  [ "$irregular" -eq 0 ]

  rm -rf "$cache_dir"
}

# ---- cache: unwritable cache folder falls back to correct answer ----

@test "unwritable cache folder falls back correctly" {
  _setup_cache_pair "gaia-public/plugins/gaia/perf/shared/file.sh" \
                    "gaia-public/plugins/gaia/perf/shared/file.sh"

  # Use a regular file as the cache dir so mkdir inside it fails.
  local bad_cache; bad_cache="$(mktemp)"
  export GAIA_IC_CACHE_DIR="$bad_cache"

  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 1 ]
  grep -q 'FAIL rule (c)' "$_CC_OUT"

  rm -f "$bad_cache"
}

@test "failing mktemp inside cache falls back correctly" {
  _setup_cache_pair "gaia-public/plugins/gaia/perf/shared/file.sh" \
                    "gaia-public/plugins/gaia/perf/shared/file.sh"

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # Stand-in mktemp that fails only for paths inside the cache dir.
  local si_dir="$TEST_DIR/mktemp-si"
  mkdir -p "$si_dir"
  local real_mktemp; real_mktemp="$(command -v mktemp)"
  cat > "$si_dir/mktemp" <<SH
#!/bin/sh
for _a in "\$@"; do
  case "\$_a" in "${cache_dir}"*) exit 1 ;; esac
done
exec "$real_mktemp" "\$@"
SH
  chmod +x "$si_dir/mktemp"

  # Reference no-cache answer.
  local out_ref="$TEST_DIR/mkt_ref" err_ref="$TEST_DIR/mkt_eref"
  local rc_ref=0
  GAIA_IC_CACHE_DIR= bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >"$out_ref" 2>"$err_ref" || rc_ref=$?

  # Run with the failing mktemp.
  local out_c="$TEST_DIR/mkt_c" err_c="$TEST_DIR/mkt_ec"
  local rc_c=0
  PATH="$si_dir:$PATH" bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >"$out_c" 2>"$err_c" || rc_c=$?

  # Answer must be exit 1 with "FAIL rule (c)".
  [ "$rc_c" -eq 1 ]
  grep -q 'FAIL rule (c)' "$out_c"
  [ "$rc_c" -eq "$rc_ref" ]
  diff "$out_c" "$out_ref"
  # Error output must not contain extra messages beyond what no-cache prints.
  diff "$err_c" "$err_ref"

  rm -rf "$cache_dir" "$si_dir"
}

# ---- timed-run helper prints measurement and decides correctly ----

@test "timed helper prints measurement and decides correctly" {
  _setup_perf_fixture 2

  # Generous limit: should pass.
  local fd3_out; fd3_out="$(mktemp)"
  local rc=0
  _perf_run_timed 60 bash "$IC_SCRIPT" --candidate sprint-900 \
    3>"$fd3_out" || rc=$?
  [ "$rc" -eq 0 ]
  grep -q 'measured' "$fd3_out"
  grep -q 'limit 60 s' "$fd3_out"

  # Negative limit: any real elapsed time exceeds it, so the helper must fail.
  : > "$fd3_out"
  rc=0
  _perf_run_timed -1 bash "$IC_SCRIPT" --candidate sprint-900 \
    3>"$fd3_out" || rc=$?
  [ "$rc" -ne 0 ]
  grep -q 'measured' "$fd3_out"
  grep -q 'limit -1 s' "$fd3_out"

  rm -f "$fd3_out"
}

@test "time limit is compared exactly" {
  _perf_check 1.99 2
  _perf_check 2 2
  _perf_check 2.0 2
  ! _perf_check 2.01 2 || false
  ! _perf_check 2.18 2 || false
  ! _perf_check 5.5 5 || false
  ! _perf_check 10.1 9 || false
}

# ---- missing config resolver stops the check ----

@test "missing config resolver stops the check" {
  _setup_cache_pair
  # Work in a copy of the scripts folder.
  local scripts_copy="$TEST_DIR/scripts-copy-cfg"
  cp -R "$BATS_TEST_SCRIPT_DIR/scripts" "$scripts_copy"
  rm -f "$scripts_copy/resolve-config.sh"

  local out="$TEST_DIR/cfg_out"
  local rc=0
  bash "$scripts_copy/independence-check.sh" \
    --candidate sprint-900 --active sprint-901 >"$out" 2>&1 || rc=$?

  # Must fail with no PASS line.
  [ "$rc" -eq 1 ]
  ! grep -q 'PASS' "$out"
}

# ---- all-glob stories with no matches are refused ----

@test "stories with only unmatched wildcards are refused" {
  _create_sprint "sprint-900" "active" \
    "E900-S1:E900:gaia-public/plugins/gaia/perf/no-match-*.zzz"
  _create_sprint "sprint-901" "active" \
    "E901-S1:E901:gaia-public/plugins/gaia/perf/also-no-match-*.zzz"

  # Without cache: must fail with "all entries zero-match globs".
  local out_n="$TEST_DIR/zm_out_n" err_n="$TEST_DIR/zm_err_n"
  local rc_n=0
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >"$out_n" 2>"$err_n" || rc_n=$?
  [ "$rc_n" -eq 1 ]
  grep -q 'all entries zero-match globs' "$out_n"

  # With cache: same answer.
  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"
  local out_c="$TEST_DIR/zm_out_c"
  local rc_c=0
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >"$out_c" 2>/dev/null || rc_c=$?
  [ "$rc_c" -eq 1 ]
  grep -q 'all entries zero-match globs' "$out_c"

  rm -rf "$cache_dir"
}

# ---- cache: folder in place of a cache entry ----

@test "folder in place of a cache entry gives the right answer" {
  _create_sprint "sprint-900" "active" \
    "E900-S1:E900:gaia-public/plugins/gaia/perf/dir-900-1/file.sh" \
    "E900-S2:E900:gaia-public/plugins/gaia/perf/dir-900-2/file.sh"
  _create_sprint "sprint-901" "active" \
    "E901-S1:E901:gaia-public/plugins/gaia/perf/dir-901-1/file.sh" \
    "E901-S2:E901:gaia-public/plugins/gaia/perf/dir-901-2/file.sh"
  mkdir -p "$TEST_DIR/gaia-public/plugins/gaia/perf"/{dir-900-1,dir-900-2,dir-901-1,dir-901-2}
  touch "$TEST_DIR/gaia-public/plugins/gaia/perf"/{dir-900-1,dir-900-2,dir-901-1,dir-901-2}/file.sh

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"

  # Fill cache.
  bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901 \
    >/dev/null 2>&1 || true

  # Replace the FIRST entry with a folder containing a file.
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  local cid
  cid="$(printf '%s' "$sf" | md5sum 2>/dev/null | cut -d' ' -f1)"
  [ -z "$cid" ] && cid="$(printf '%s' "$sf" | md5 2>/dev/null)"
  rm -f "$cache_dir/$cid"
  mkdir -p "$cache_dir/$cid"
  echo "content" > "$cache_dir/$cid/child.txt"

  # No overlap: must still pass, same as without cache.
  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 0 ]

  # The folder and its content must still be there.
  [ -d "$cache_dir/$cid" ]
  [ -f "$cache_dir/$cid/child.txt" ]

  # Now make an overlap in a later story and verify it is caught.
  local sf2="$IMPL_DIR/epic-e900/E900-S2-test-story/story.md"
  sed 's/dir-900-2/dir-901-1/' "$sf2" > "${sf2}.new"
  mv -f "${sf2}.new" "$sf2"

  _run_and_compare_cache --candidate sprint-900 --active sprint-901
  [ "$_CC_RC" -eq 1 ]
  grep -q 'FAIL rule (c)' "$_CC_OUT"

  # Folder still intact.
  [ -d "$cache_dir/$cid" ]
  [ -f "$cache_dir/$cid/child.txt" ]

  rm -rf "$cache_dir"
}

# ---- story fields: the whole value counts ----

# Write E900-S1 with the given lines as its fields (printf escapes work).
_write_fields() {
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  printf '%b' "---\nkey: \"E900-S1\"\n$1---\n# Story\n" > "$sf"
}

@test "text behind a dependency is part of the value, whatever separates it" {
  _setup_cache_pair
  printf -- '- E990-S1: known\n' >> "$PLANNING_DIR/epics-and-stories.md"
  local ts='predicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-900-1/file.sh"]\n'
  local ep='epic: "E900"\n'
  local field sep form rc ok=1

  # The clean spellings pass.
  _write_fields "${ep}${ts}depends_on:\n  - E990-S1\nblocks: [\"E990-S1\"]\n"
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null

  _write_fields "${ep}${ts}depends_on: [E990-S1\t\000]\n"
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null 2>&1

  # A comment behind the key makes the reference unknown.
  for field in depends_on blocks; do
    for sep in '\t' ' ' '\t\t' ' \t' '\000' '\t\000'; do
      for form in "${field}:\n  - E990-S1${sep}# note\n" \
                  "${field}: [E990-S1${sep}# note]\n" \
                  "${field}: [\"E990-S1${sep}# note\", \"E990-S1\"]\n" \
                  "${field}:\n  - E990-S1${sep}# note\r\n"; do
        _write_fields "${ep}${ts}${form}"
        rc=0
        bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/fo" 2>/dev/null || rc=$?
        if [ "$rc" -ne 1 ] || ! grep -q 'unknown key: E990-S1.*# note' "$TEST_DIR/fo"; then
          printf '# accepted (rc=%d): %s\n' "$rc" "$form" >&3; ok=0
        fi
      done
    done
  done
  [ "$ok" -eq 1 ]
}

@test "zero byte hides neither a dependency nor a shared epic" {
  _setup_cache_pair
  local ts='predicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-900-1/file.sh"]\n'
  local rc form
  for form in 'depends_on: ["E901-S1\000"]\n' 'blocks:\n  - E901-S1\000\n' 'depends_on: [E90\00001-S1]\n'; do
    _write_fields "epic: \"E900\"\n${ts}${form}"
    rc=0
    bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/zo" 2>/dev/null || rc=$?
    [ "$rc" -eq 1 ]
    grep -q 'FAIL rule (a): E900-S1 -> E901-S1' "$TEST_DIR/zo"
  done
  for form in '"E901\000"' 'E9\000001' '\000E901' 'E901\t# note'; do
    _write_fields "epic: ${form}\n${ts}"
    rc=0
    bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/zo" 2>/dev/null || rc=$?
    [ "$rc" -eq 1 ]
    grep -q 'FAIL rule (b): shared epic E901' "$TEST_DIR/zo"
  done
  # An epic of nothing but a zero byte is a missing epic.
  _write_fields "epic: \000\n${ts}"
  rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/zo" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ]
  grep -q 'missing epic: .*/E900-S1-test-story/story.md$' "$TEST_DIR/zo"
}

@test "no readable story at all is a refusal, not a crash" {
  _setup_cache_pair
  local a="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  local b="$IMPL_DIR/epic-e901/E901-S1-test-story/story.md"
  local rc=0
  : > "$a"; : > "$b"
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/no" 2>"$TEST_DIR/ne" || rc=$?
  [ "$rc" -eq 1 ]
  [ "$(cat "$TEST_DIR/no")" = "FAIL indeterminate: unparseable file: $a" ]
  [ "$(cat "$TEST_DIR/ne")" = "FAIL indeterminate: unparseable file: $a" ]
  rm -f "$a" "$b"
  rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/no" 2>"$TEST_DIR/ne" || rc=$?
  [ "$rc" -eq 1 ]
  [ "$(cat "$TEST_DIR/no")" = "FAIL indeterminate: missing file: E900-S1" ]
  [ "$(cat "$TEST_DIR/ne")" = "FAIL indeterminate: missing file: E900-S1" ]

  # Two sprints without stories: nothing to compare, nothing to refuse.
  local s
  for s in 900 901; do
    printf 'sprint_id: "sprint-%s"\nstatus: active\nstories: []\n' "$s" > "$STATE_DIR/sprint-status-sprint-$s.yaml"
  done
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/no" 2>"$TEST_DIR/ne"
  grep -q 'PASS rules (a),(b): sprint-900 vs sprint-901' "$TEST_DIR/no"
  [ ! -s "$TEST_DIR/ne" ]
}

@test "entry with the word of the closing cache line stays in the cache" {
  _setup_cache_pair
  local sf="$IMPL_DIR/epic-e900/E900-S1-test-story/story.md"
  # The part before the first tab is the path of the other sprint.
  _write_fields 'epic: "E900"\npredicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-901-1/file.sh\tMETA\t1", "gaia-public/new.sh"]\n'
  grep -q "$(printf 'file.sh\tMETA\t1')" "$sf"

  local cache_dir; cache_dir="$(mktemp -d)"
  export GAIA_IC_CACHE_DIR="$cache_dir"
  local run
  for run in fill cached again; do
    _run_and_compare_cache --candidate sprint-900
    [ "$_CC_RC" -eq 1 ]
    grep -q 'FAIL rule (c): paths overlap E900-S1 and E901-S1' "$_CC_OUT"
  done
  # And the entry is used: a complete entry with all three data lines.
  local cid
  cid="$(printf '%s' "$sf" | md5sum 2>/dev/null | cut -d' ' -f1)"
  [ -n "$cid" ] || cid="$(printf '%s' "$sf" | md5)"
  [ "$(wc -l < "$cache_dir/$cid" | tr -d ' ')" -eq 5 ]
  touch -t 202001010000.00 "$cache_dir"/*
  : > "$TEST_DIR/now"
  touch -t 202101010000.00 "$TEST_DIR/now"
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null 2>&1 || true
  [ -z "$(find "$cache_dir" -type f -newer "$TEST_DIR/now")" ]
  rm -rf "$cache_dir"
}

# ---- wildcard entries are handled as plain text ----

@test "wildcard entries reach the search as one argument each" {
  local d="gaia-public/plugins/gaia/perf"
  _setup_cache_pair
  mkdir -p "$TEST_DIR/$d/it's # a {b} ~ %s !x" "$TEST_DIR/$d/dir-901-1"
  touch "$TEST_DIR/$d/it's # a {b} ~ %s !x/new 1.sh"
  _write_fields "epic: \"E900\"\npredicted_touch_set:\n  - \"$d/it's # a {b} ~ %s !x/new*.sh\"\n  - \"$d/dir-900-?/f*\"\n"

  # Stand-in that notes every argument of the search on its own line.
  local si="$TEST_DIR/find-si" real; real="$(command -v find)"
  mkdir -p "$si"
  cat > "$si/find" <<SH
#!/bin/sh
for a in "\$@"; do printf '[%s]\n' "\$a"; done >> "$TEST_DIR/find-args"
exec "$real" "\$@"
SH
  chmod +x "$si/find"
  PATH="$si:$PATH" bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/wo"
  grep -q 'PASS rules (c),(d)' "$TEST_DIR/wo"
  grep -Fqx "[$TEST_DIR/$d/it's # a {b} ~ %s !x/new*.sh]" "$TEST_DIR/find-args"
  grep -Fqx "[$TEST_DIR/$d/dir-900-?/f*]" "$TEST_DIR/find-args"

  # The second pattern counts too, and worktrees stay out of the search.
  mkdir -p "$TEST_DIR/.gaia-worktrees/w/perf"
  touch "$TEST_DIR/.gaia-worktrees/w/perf/only-here.sh"
  _write_fields "epic: \"E900\"\npredicted_touch_set: [\"*/perf/only-here*\"]\n"
  local rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/wo" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ]
  grep -q 'all entries zero-match globs' "$TEST_DIR/wo"

  _write_fields "epic: \"E900\"\npredicted_touch_set: [\"$d/none*\", \"$d/dir-901-1/f*\"]\n"
  rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/wo" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ]
  grep -q 'FAIL rule (c)' "$TEST_DIR/wo"
}

@test "entry with a double quote inside is refused" {
  _setup_cache_pair
  local d="gaia-public/plugins/gaia/perf" e rc
  for e in "$d/a\"b*.sh" "$d/a\"b.sh" "$d/dir-900-1/file.sh\" # note"; do
    _write_fields "epic: \"E900\"\npredicted_touch_set:\n  - \"$e\n"
    rc=0
    bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/qo" 2>"$TEST_DIR/qe" || rc=$?
    [ "$rc" -eq 1 ]
    grep -Fq "FAIL indeterminate: denylist rejected: $e in " "$TEST_DIR/qo"
    grep -Fq "FAIL indeterminate: denylist rejected: $e in " "$TEST_DIR/qe"
  done
}

# ---- references outside the sprints ----

@test "references are looked up in epics file, shards and story files" {
  _setup_cache_pair
  printf 'x E990-S1, y\nE990-S22 and aE990-S3 and E990-S4b and _E990-S5\n(E990-S6)E990-S7-x E990-S31E990-S32 E990-S8' \
    >> "$PLANNING_DIR/epics-and-stories.md"
  mkdir -p "$SHARDS_DIR/deep"
  printf 'E991-S' > "$SHARDS_DIR/a.md"
  printf '2 | E991-S1' > "$SHARDS_DIR/b.md"
  printf '%s' '| E991-S3 |' > "$SHARDS_DIR/deep/c d.txt"
  # Story files in the three layouts: one is known, two are not.
  mkdir -p "$IMPL_DIR/epic-e992/E992-S1-one" "$IMPL_DIR/epic-e992/E992-S2-a" "$IMPL_DIR/epic-e993/E992-S2-b" \
           "$IMPL_DIR/epic-e992/stories/E992-S9-evidence" "$IMPL_DIR/epic-e993/stories" "$IMPL_DIR/epic-e992/E992-S61-long"
  touch "$IMPL_DIR/epic-e992/E992-S1-one/story.md" "$IMPL_DIR/epic-e992/E992-S2-a/story.md" \
        "$IMPL_DIR/epic-e993/E992-S2-b/story.md" "$IMPL_DIR/epic-e992/stories/E992-S3-n.md" \
        "$IMPL_DIR/epic-e992/stories/E992-S4-n.md" "$IMPL_DIR/epic-e993/stories/E992-S4-m.md" \
        "$IMPL_DIR/E992-S5-flat.md" "$IMPL_DIR/E992-S7-f.md" "$IMPL_DIR/E992-S7-g.md" \
        "$IMPL_DIR/epic-e992/stories/E992-S9-evidence/story.md" "$IMPL_DIR/epic-e992/E992-S61-long/story.md" \
        "$IMPL_DIR/E992-S2-flat.md" "$IMPL_DIR/E992-S4-flat.md" "$IMPL_DIR/E992-S1-flat.md"

  local key want got ok=1
  while read -r key want; do
    _write_fields "epic: \"E900\"\npredicted_touch_set: [\"gaia-public/new.sh\"]\ndepends_on: [$key]\n"
    got=known
    bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/ro" 2>/dev/null || got=unknown
    if [ "$got" = unknown ] && ! grep -Fqx "FAIL indeterminate: unknown key: $key" "$TEST_DIR/ro"; then got=other; fi
    if [ "$got" != "$want" ]; then printf '# %s: %s, expected %s\n' "$key" "$got" "$want" >&3; ok=0; fi
  done <<'REFS'
E990-S1 known
E990-S2 unknown
E990-S22 known
E990-S3 unknown
E990-S4 unknown
E990-S5 unknown
E990-S6 known
E990-S7 known
E990-S8 known
E990-S31 unknown
E990-S32 unknown
E991-S1 known
E991-S2 unknown
E991-S3 known
E992-S1 known
E992-S2 unknown
E992-S3 known
E992-S4 unknown
E992-S5 known
E992-S6 unknown
E992-S7 unknown
E992-S9 unknown
REFS
  [ "$ok" -eq 1 ]

  # Several unknown ones: the first in key order is named; known ones of
  # every source beside it do not hide it.
  _write_fields "epic: \"E900\"\npredicted_touch_set: [\"gaia-public/new.sh\"]\ndepends_on: [E992-S9, E990-S1, E991-S2, E992-S1, 'E991-S1 x', E991-S3]\n"
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/ro" 2>/dev/null || true
  [ "$(cat "$TEST_DIR/ro")" = "FAIL indeterminate: unknown key: E991-S1 x" ]
}

@test "reference with a pattern sign is used as a pattern on the sprints only" {
  _setup_cache_pair
  printf -- '- E990-S1: known\n' >> "$PLANNING_DIR/epics-and-stories.md"
  local head='epic: "E900"\npredicted_touch_set: ["gaia-public/new.sh"]\n' rc=0
  _write_fields "${head}depends_on: [\"E90.-S1\"]\n"
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null
  _write_fields "${head}depends_on: [\"E99.-S1\"]\n"
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/po" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ]
  grep -Fqx 'FAIL indeterminate: unknown key: E99.-S1' "$TEST_DIR/po"
}

@test "depends_on and blocks point in opposite directions" {
  _setup_cache_pair
  _create_sprint "sprint-900" "active" "E900-S1:E900:gaia-public/a.sh" "E900-S2:E900:gaia-public/b.sh"
  local head='epic: "E900"\npredicted_touch_set: ["gaia-public/a.sh"]\n' rc=0
  _write_fields "${head}depends_on: [E900-S2]\nblocks: [E900-S2]\n"
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/co" 2>/dev/null || rc=$?
  [ "$rc" -eq 1 ]
  grep -q 'FAIL indeterminate: cycle detected' "$TEST_DIR/co"
  # The same relation written down on both stories is no cycle.
  _write_fields "${head}depends_on: [E900-S2]\n"
  sed 's/^blocks: .*/blocks: ["E900-S1"]/' "$IMPL_DIR/epic-e900/E900-S2-test-story/story.md" > "$TEST_DIR/s2"
  cp "$TEST_DIR/s2" "$IMPL_DIR/epic-e900/E900-S2-test-story/story.md"
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null
}

# ---- folders and planning files of several stories ----

# Give a story of sprint 900 or 901 this touch set and these config sections.
_set_touch() {
  local key="$1" ts="$2" cs="$3" e
  e="$(printf '%s' "${key%%-*}" | tr '[:upper:]' '[:lower:]')"
  printf -- '---\nkey: "%s"\nepic: "%s"\npredicted_touch_set: [%s]\npredicted_config_sections: [%s]\n---\n' \
    "$key" "${key%%-*}" "$ts" "$cs" > "$IMPL_DIR/epic-$e/$key-test-story/story.md"
}

_expect_fail() {
  local rc=0
  bash "$IC_SCRIPT" --candidate sprint-900 >"$TEST_DIR/xo" 2>/dev/null || rc=$?
  if [ "$rc" -ne 1 ] || ! grep -Fq "$1" "$TEST_DIR/xo"; then
    printf '# rc=%d, expected: %s\n' "$rc" "$1" >&3; sed 's/^/# /' "$TEST_DIR/xo" >&3; return 1
  fi
}

@test "folder of either sprint covers the other sprint's file" {
  _setup_cache_pair
  _set_touch E900-S1 '"gaia-public/docs/"' ''
  _set_touch E901-S1 '"gaia-public/new.sh", "gaia-public/docs/deep/new.md"' ''
  _expect_fail 'FAIL rule (c): paths overlap ? and ?: gaia-public/docs/ contains gaia-public/docs/deep/new.md (sprint-900 -> sprint-901)'
  _set_touch E901-S1 '"gaia-public/other/"' ''
  _set_touch E900-S1 '"gaia-public/new.sh", "gaia-public/other/x.md"' ''
  _expect_fail 'FAIL rule (c): paths overlap ? and ?: gaia-public/other/ contains gaia-public/other/x.md (sprint-900 -> sprint-901)'
  _set_touch E900-S1 '"gaia-public/others/"' ''
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null
}

@test "config sections and planning files are compared for every pair of stories" {
  # The second story stands first in both state files.
  _create_sprint "sprint-900" "active" "E900-S2:E900:x/a.sh" "E900-S1:E900:x/b.sh"
  _create_sprint "sprint-901" "active" "E901-S2:E901:x/c.sh" "E901-S1:E901:x/d.sh"
  local cfg='".gaia/config/project-config.yaml"' prd='.gaia/artifacts/planning-artifacts/prd'
  # Lowest pair of keys first: S1 with S2 share "zeta".
  _set_touch E900-S1 "$cfg" '"zeta"'
  _set_touch E900-S2 "$cfg" '"beta", "alpha"'
  _set_touch E901-S1 "$cfg" '"gamma"'
  _set_touch E901-S2 "$cfg" '"zeta", "beta", "alpha"'
  _expect_fail 'FAIL rule (d): config section "zeta" (sprint-900 -> sprint-901)'
  # Only the last pair shares; the first name in order is shown.
  _set_touch E900-S1 "$cfg" '"delta"'
  _expect_fail 'FAIL rule (d): config section "alpha" (sprint-900 -> sprint-901)'
  # Different sections do not hide a planning file that both touch.
  _set_touch E901-S2 "$cfg, \"$prd/one.md\"" '"eta"'
  _set_touch E900-S2 "$cfg, \"$prd/two.md\"" '"beta"'
  _expect_fail 'FAIL rule (d): planning-artifact conflict on prd (sprint-900 -> sprint-901)'
  # A link into the planning folder counts as the file behind it.
  mkdir -p "$PLANNING_DIR/prd"
  touch "$PLANNING_DIR/prd/two.md"
  ln -s "$PLANNING_DIR/prd" "$TEST_DIR/link"
  _set_touch E900-S2 "$cfg, \"link/two.md\"" '"beta"'
  _expect_fail 'FAIL rule (d): planning-artifact conflict on prd (sprint-900 -> sprint-901)'
  # Nothing shared.
  _set_touch E900-S2 "$cfg" '"beta"'
  bash "$IC_SCRIPT" --candidate sprint-900 >/dev/null
}

# ---- program count with shard and story-file references, folders, sections ----

# Turns the performance fixture into the costly one: every story refers to
# a key that only a shard has and to one that only has a story file, and
# names a folder, a planning file's folder entry and the config file with
# sections of its own sprint.
_costly_fixture() {
  local n="$1" s i key sf
  rm -rf "$IMPL_DIR"/epic-e99*
  : > "$SHARDS_DIR/E991.md"
  for s in 900 901 902; do
    for i in $(seq 1 "$n"); do
      key="E${s}-S${i}"; sf="$IMPL_DIR/epic-e${s}/${key}-perf/story.md"
      printf -- '- E991-S%s%s: shard only\n' "$s" "$i" >> "$SHARDS_DIR/E991.md"
      mkdir -p "$IMPL_DIR/epic-e992/E992-S${s}${i}-x"
      touch "$IMPL_DIR/epic-e992/E992-S${s}${i}-x/story.md"
      cat > "$sf" <<STORY
---
key: "${key}"
epic: "E${s}"
predicted_touch_set: ["gaia-public/plugins/gaia/perf/dir-${s}-${i}/", ".gaia/config/project-config.yaml", ".gaia/artifacts/planning-artifacts/notes-${s}/"]
predicted_config_sections: ["part_${s}", "extra_${s}_${i}"]
depends_on: ["E991-S${s}${i}"]
blocks: ["E992-S${s}${i}"]
---
STORY
    done
  done
}

_compare_costly_counts() {
  local mode="$1"
  local scripts_copy="$TEST_DIR/scripts-copy"
  cp -R "$BATS_TEST_SCRIPT_DIR/scripts" "$scripts_copy"
  local f
  for f in "$scripts_copy/independence-check.sh"; do
    sed 's|/usr/bin/grep|grep|g' "$f" > "$f.tmp"; mv "$f.tmp" "$f"
  done
  local standin_dir; standin_dir="$(mktemp -d)"
  _setup_standins "$standin_dir"
  cp "$PLANNING_DIR/epics-and-stories.md" "$TEST_DIR/epics-orig.md"
  _COUNT_FIXTURE=_costly_fixture
  local log_a="$TEST_DIR/log_a" log_b="$TEST_DIR/log_b"
  _count_programs 2 "$mode" "$scripts_copy/independence-check.sh" "$standin_dir" "$log_a"
  _count_programs 6 "$mode" "$scripts_copy/independence-check.sh" "$standin_dir" "$log_b"
  rm -rf "$standin_dir"
  local count_a count_b
  count_a="$(wc -l < "$log_a" | tr -d ' ')"; count_b="$(wc -l < "$log_b" | tr -d ' ')"
  [ "$count_a" -gt 0 ]
  if [ "$count_a" -ne "$count_b" ]; then
    printf '# 6 stories: %d programs, 18 stories: %d\n' "$count_a" "$count_b" >&3
    sort "$log_b" | uniq -c | sort -rn | head -8 | sed 's/^/#   /' >&3
    false
  fi
}

@test "program count constant with costly stories and filled cache" {
  _compare_costly_counts cache
}

@test "program count constant with costly stories without cache" {
  _compare_costly_counts nocache
}

# ---------------------------------------------------------------------------
# State files of the other sprints, found beside the first one
# ---------------------------------------------------------------------------

@test "state tool is called once however many sprints are active" {
  _setup_perf_fixture 2
  local copy="$TEST_DIR/scripts-copy" log="$TEST_DIR/state-calls"
  cp -R "$BATS_TEST_SCRIPT_DIR/scripts" "$copy"
  mv "$copy/sprint-state.sh" "$copy/sprint-state-real.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexec "%s" "$@"\n' "$log" "$copy/sprint-state-real.sh" > "$copy/sprint-state.sh"
  chmod +x "$copy/sprint-state.sh"
  run bash "$copy/independence-check.sh" --candidate sprint-900
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS rules (c),(d): sprint-900 vs sprint-901"* ]]
  [[ "$output" == *"PASS rules (c),(d): sprint-900 vs sprint-902"* ]]
  [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ]
}

@test "old items block of another sprint is rewritten and its stories are compared" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:a/same.sh" # lint-pack:allow leaked-identifiers — made-up example key
  _create_sprint "sprint-901" "active" "E901-S1:E901:a/same.sh" # lint-pack:allow leaked-identifiers — made-up example key
  mkdir -p "$TEST_DIR/a"; : > "$TEST_DIR/a/same.sh"
  local f="$STATE_DIR/sprint-status-sprint-901.yaml"
  sed 's/^stories:/items:/' "$f" > "$f.new"; mv "$f.new" "$f"
  run bash "$IC_SCRIPT" --candidate sprint-900
  [ "$status" -eq 1 ]
  [[ "$output" == *"FAIL rule (c): paths overlap E900-S1 and E901-S1: a/same.sh"* ]] # lint-pack:allow leaked-identifiers — made-up example key
  grep -q '^stories:' "$f"
  ! grep -q '^items' "$f" || false
}

@test "sprint id that the state tool refuses is refused beside a good file too" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:a/one.sh" # lint-pack:allow leaked-identifiers — made-up example key
  _create_sprint "sprint-901" "active" "E901-S1:E901:a/two.sh" # lint-pack:allow leaked-identifiers — made-up example key
  local id
  for id in "sprint 901" "_901"; do
    cp "$STATE_DIR/sprint-status-sprint-901.yaml" "$STATE_DIR/sprint-status-$id.yaml"
    run bash "$IC_SCRIPT" --candidate sprint-900 --active "$id"
    [ "$status" -eq 1 ]
    [[ "$output" == *"unable to read dependency structure"* ]]
  done
  run bash "$IC_SCRIPT" --candidate sprint-900 --active "sprint-999"
  [ "$status" -eq 1 ]
  [[ "$output" == *"unable to read dependency structure"* ]]
}

@test "path limit of the state tool holds for the other sprints too" {
  _create_sprint "sprint-900" "active" "E900-S1:E900:a/one.sh" # lint-pack:allow leaked-identifiers — made-up example key
  _create_sprint "sprint-901-with-a-long-name" "active" "E901-S1:E901:a/two.sh" # lint-pack:allow leaked-identifiers — made-up example key
  local first="$STATE_DIR/sprint-status-sprint-900.yaml"
  GAIA_PATH_MAX="$((${#first} + 5))" run bash "$IC_SCRIPT" --candidate sprint-900
  [ "$status" -eq 1 ]
  [[ "$output" == *"unable to read dependency structure"* ]]
  run bash "$IC_SCRIPT" --candidate sprint-900
  [ "$status" -eq 0 ]
}

@test "single state file is never taken for the file of another sprint" {
  # A limit above 1 and only the single file: the answer names no sprint.
  _create_sprint "sprint-900" "active" "E900-S1:E900:a/one.sh" # lint-pack:allow leaked-identifiers — made-up example key
  mv "$STATE_DIR/sprint-status-sprint-900.yaml" "$STATE_DIR/sprint-status.yaml"
  run bash "$IC_SCRIPT" --candidate sprint-900 --active sprint-901
  [ "$status" -eq 1 ]
  [[ "$output" == *"unable to read dependency structure"* ]]
}

# ---------------------------------------------------------------------------
# Lists that are empty: planned files that do not exist yet
# ---------------------------------------------------------------------------

# Run a function once per awk of this machine, each as "awk" in PATH.
_with_every_awk() {
  local real name dir old_path="$PATH"
  for name in awk mawk gawk busybox; do
    real="$(command -v "$name")" || continue
    dir="$TEST_DIR/awk-$name"
    mkdir -p "$dir"
    if [ "$name" = busybox ]; then
      "$real" awk 'BEGIN { exit 0 }' 2>/dev/null || continue
      printf '#!/bin/sh\nexec "%s" awk "$@"\n' "$real" > "$dir/awk"
    else
      printf '#!/bin/sh\nexec "%s" "$@"\n' "$real" > "$dir/awk"
    fi
    chmod +x "$dir/awk"
    PATH="$dir:$old_path"
    printf '# with %s\n' "$name"
    "$@"
    PATH="$old_path"
  done
}

# _answer <exit code> <text>: the check says this, without a cache, with an
# empty one and with a filled one.
_answer() {
  local cache="$TEST_DIR/answer-cache" mode
  rm -rf "$cache"; mkdir "$cache"
  for mode in none empty filled; do
    if [ "$mode" = none ]; then
      run bash "$IC_SCRIPT" --candidate sprint-900
    else
      GAIA_IC_CACHE_DIR="$cache" run bash "$IC_SCRIPT" --candidate sprint-900
    fi
    if [ "$status" -ne "$1" ] || [[ "$output" != *"$2"* ]]; then
      printf 'cache %s, exit %s, wanted %s and: %s\n%s\n' "$mode" "$status" "$1" "$2" "$output"
      return 1
    fi
  done
}

# _plan <touch of E900-S1> <touch of E901-S1>: each like  a/x.sh", "a/y.sh # lint-pack:allow leaked-identifiers — made-up example key
_plan() {
  rm -rf "$IMPL_DIR" "$STATE_DIR"/sprint-status-*.yaml
  mkdir -p "$IMPL_DIR"
  _create_sprint "sprint-900" "active" "E900-S1:E900:$1" # lint-pack:allow leaked-identifiers — made-up example key
  _create_sprint "sprint-901" "active" "E901-S1:E901:$2" # lint-pack:allow leaked-identifiers — made-up example key
}
_PASS_CD='PASS rules (c),(d): sprint-900 vs sprint-901'
_hit() { printf 'FAIL rule (c): paths overlap E900-S1 and E901-S1: %s (sprint-900 -> sprint-901)' "$1"; } # lint-pack:allow leaked-identifiers — made-up example key

_only_new_files() {
  _plan 'n/same.sh' 'n/same.sh'
  _answer 1 "$(_hit n/same.sh)"
  _plan 'n/one.sh", "n/same.sh' 'n/two.sh", "n/same.sh", "n/three.sh'
  _answer 1 "$(_hit n/same.sh)"
  # The same kind of plan without a shared file passes.
  _plan 'n/one.sh' 'n/two.sh'
  _answer 0 "$_PASS_CD"
}
@test "two sprints that plan only the same new file overlap" {
  _with_every_awk _only_new_files
}

_new_and_present_files() {
  mkdir -p "$TEST_DIR/o"
  : > "$TEST_DIR/o/here.sh"
  _plan 'n/same.sh' 'o/here.sh", "n/same.sh'
  _answer 1 "$(_hit n/same.sh)"
  _plan 'o/here.sh", "n/same.sh' 'n/same.sh'
  _answer 1 "$(_hit n/same.sh)"
  _plan 'o/here.sh", "n/one.sh' 'o/here.sh", "n/two.sh'
  _answer 1 "$(_hit o/here.sh)"
  _plan 'o/here.sh' 'n/two.sh'
  _answer 0 "$_PASS_CD"
}
@test "new and present files are compared together" {
  _with_every_awk _new_and_present_files
}

_renamed_file() {
  # Both plan to rename the file: it is there under the old name.
  mkdir -p "$TEST_DIR/r"
  : > "$TEST_DIR/r/old.sh"
  _plan 'r/old.sh", "r/new.sh' 'r/new.sh'
  _answer 1 "$(_hit r/new.sh)"
  # Renamed by other work since: both plans name a file that is gone.
  mv "$TEST_DIR/r/old.sh" "$TEST_DIR/r/else.sh"
  _plan 'r/old.sh' 'r/old.sh'
  _answer 1 "$(_hit r/old.sh)"
  _plan 'r/old.sh", "r/new.sh' 'r/new.sh'
  _answer 1 "$(_hit r/new.sh)"
}
@test "renamed file is compared under the old and the new name" {
  _with_every_awk _renamed_file
}

_empty_lists() {
  _plan '' ''
  _answer 0 "$_PASS_CD"
  _plan '' 'n/two.sh'
  _answer 0 "$_PASS_CD"
  _plan 'n/one.sh' ''
  _answer 0 "$_PASS_CD"
  # Empty list of one story, a shared new file in the next one.
  _plan '' 'n/same.sh'
  _create_sprint "sprint-900" "active" "E900-S1:E900:" "E900-S2:E900:n/same.sh" # lint-pack:allow leaked-identifiers — made-up example key
  _answer 1 'paths overlap E900-S2 and E901-S1: n/same.sh' # lint-pack:allow leaked-identifiers — made-up example key
  # A sprint without stories.
  _create_sprint "sprint-900" "active"
  _answer 0 "$_PASS_CD"
  # No story at all.
  _create_sprint "sprint-901" "active"
  _answer 0 "$_PASS_CD"
}
@test "empty lists pass and do not hide the list of another story" {
  _with_every_awk _empty_lists
}

_new_files_and_wildcards() {
  _plan 'n/same.sh' 'n/*.sh", "m/other.sh'
  _answer 1 'n/same.sh matches n/*.sh'
  _plan 'n/", "m/one.sh' 'n/deep/new.sh'
  _answer 1 'n/ contains n/deep/new.sh'
  # A wildcard that matches nothing beside the same new file.
  _plan 'n/same.sh", "k/*.sh' 'n/same.sh", "j/*.sh'
  _answer 1 "$(_hit n/same.sh)"
  # Only wildcards, and none matches a file: no answer is possible.
  _plan 'k/*.sh' 'n/same.sh'
  _answer 1 'all entries zero-match globs'
}
@test "new files are compared with wildcards and folders" {
  _with_every_awk _new_files_and_wildcards
}

@test "failed step that builds a list refuses instead of passing" {
  local real dir="$TEST_DIR/bad-awk" mark
  real="$(command -v awk)"
  mkdir -p "$dir" "$TEST_DIR/w"
  : > "$TEST_DIR/w/a.sh"
  _plan 'n/same.sh", "w/*.sh' 'n/same.sh", "v/new.sh'
  # Each word stands only in the arguments of its own pass.
  for mark in 'resolved.tsv parse' '_type.txt literals' 'all_literals.tsv pairs' 'stdir= types' '_type.txt wildcards' 'glob_map.tsv match'; do
    cat > "$dir/awk" <<SH
#!/bin/bash
all="\$*"
case "$mark" in
  *parse)     [[ "\$all" == *'if (\$1 in sprint) printf'* ]] && exit 2 ;;
  *literals)  [[ "\$all" == *'if (\$2 == "L") printf'* ]] && exit 2 ;;
  *pairs)     [[ "\$all" == *realpath_paired.tsv*all_literals.tsv* ]] && exit 2 ;;
  *types)     [[ "\$all" == *'stdir='* ]] && exit 2 ;;
  *wildcards) [[ "\$all" == *'fname in sid'* ]] && exit 2 ;;
  *match)     [[ "\$all" == *glob_match.tsv*glob_to_regex* ]] && exit 2 ;;
esac
exec "$real" "\$@"
SH
    chmod +x "$dir/awk"
    PATH="$dir:$PATH" run bash "$IC_SCRIPT" --candidate sprint-900
    printf '# %s: exit %s\n%s\n' "$mark" "$status" "$output"
    [ "$status" -eq 1 ]
    [[ "$output" == *"FAIL indeterminate: "*" list failed"* ]]
    [[ "$output" != *"$_PASS_CD"* ]]
  done
}

@test "two files of one awk pass are told apart by name" {
  [ -s "$IC_SCRIPT" ]
  # NR == FNR also holds for the second file when the first one is empty.
  ! sed 's/^[[:space:]]*#.*//' "$IC_SCRIPT" | grep -nE 'F?NR[[:space:]]*[!=]=[[:space:]]*F?NR' || false
}
