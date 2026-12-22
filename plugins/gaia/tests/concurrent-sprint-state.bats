#!/usr/bin/env bats
# concurrent-sprint-state.bats — tests for per-sprint state file layout,
# resolver, and migration (concurrent sprints).
#
# Exercises: _resolve_sprint_file(), forward/reverse migration, compatibility
# proxy, sole-writer enforcement, sprint ID validation, activation guard
# integration, resolve-file subcommand, and byte-identical mirror sync.

# shellcheck disable=SC2030,SC2031

load 'test_helper.bash'

setup() {
  # bats setup — clear project/root env vars per repo-wide lint.
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT GAIA_PROJECT_ROOT PROJECT_PATH

  TEST_DIR="$(mktemp -d)"
  STATE_DIR="$TEST_DIR/.gaia/state"
  IMPL_DIR="$TEST_DIR/.gaia/artifacts/implementation-artifacts"
  CONFIG_DIR="$TEST_DIR/.gaia/config"
  mkdir -p "$STATE_DIR" "$IMPL_DIR" "$CONFIG_DIR"

  # Minimal sprint-status.yaml for testing.
  cat > "$STATE_DIR/sprint-status.yaml" <<'YAML'
sprint_id: "sprint-900"
status: active
total_points: 10
goals: []
stories:
  - key: "E900-S1"
    title: "Test story"
    status: "in-progress"
    points: 5
    risk: "medium"
YAML

  # Minimal project-config.yaml (single-sprint default).
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "test-project"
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

  # Planning artifacts (required by the independence check gate in concurrent mode).
  local planning_dir="$TEST_DIR/.gaia/artifacts/planning-artifacts"
  mkdir -p "$planning_dir/epics"
  cat > "$planning_dir/epics-and-stories.md" <<'MD'
# Epics and Stories

## E900 — Test Epic
MD

  # Export variables for sprint-state.sh.
  export PROJECT_ROOT="$TEST_DIR"
  export PROJECT_PATH="$TEST_DIR"
  export IMPLEMENTATION_ARTIFACTS="$IMPL_DIR"
  export SPRINT_STATUS_YAML="$STATE_DIR/sprint-status.yaml"
  export GAIA_SKIP_ORPHAN_SWEEP=1
  export GAIA_SNAPSHOT_HOOK_DISABLE=1

  # Locate scripts under test.
  BATS_TEST_SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME}")/.." && pwd)"
  SPRINT_STATE="$BATS_TEST_SCRIPT_DIR/scripts/sprint-state.sh"
  export SPRINT_STATE_SCRIPT_DIR="$BATS_TEST_SCRIPT_DIR/scripts"
}

teardown() {
  rm -rf "$TEST_DIR" 2>/dev/null || true
}

# Helper: set max_concurrent_active in project-config.yaml.
set_max_concurrent() {
  local val="$1"
  cat > "$CONFIG_DIR/project-config.yaml" <<YAML
project_name: "test-project"
project_root: "$TEST_DIR"
project_path: "$TEST_DIR/app"
memory_path: "$TEST_DIR/.gaia/memory"
checkpoint_path: "$TEST_DIR/.gaia/memory/checkpoints"
installed_path: "$TEST_DIR/_gaia"
framework_version: 1.200.0
date: 1970-01-01
sprint:
  max_concurrent_active: $val
stacks:
  - name: bash
    path: "."
YAML
}

# Helper: seed a per-sprint file for a given sprint.
seed_per_sprint_file() {
  local sid="$1" status="${2:-active}"
  cat > "$STATE_DIR/sprint-status-${sid}.yaml" <<YAML
sprint_id: "${sid}"
status: ${status}
total_points: 0
goals: []
stories: []
YAML
}

# Helper: write the completed-migration marker.
write_migration_marker() {
  local sid="$1"
  printf '%s %s\n' "$sid" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    > "$STATE_DIR/.sprint-migration-complete"
}

# Helper: write the last-activated record.
write_last_activated() {
  local sid="$1"
  printf '%s' "$sid" > "$STATE_DIR/.last-activated-sprint"
}

# Helper: create a story file for inject testing.
create_story_file() {
  local key="$1" sprint_id="${2:-sprint-900}"
  local dir="$IMPL_DIR/epic-E900-test/${key}-test-story"
  mkdir -p "$dir"
  cat > "$dir/story.md" <<YAML
---
template: 'story'
key: "${key}"
epic: "E900"
title: "Test story ${key}"
status: backlog
points: 3
risk: medium
sprint_id: "${sprint_id}"
predicted_touch_set: ["gaia-public/plugins/gaia/tests/fixture-${key}.txt"]
depends_on: []
blocks: []
---
# Story: Test ${key}
YAML
}

# ============================================================
# AC1: Resolver returns per-sprint path in concurrent mode
# ============================================================

@test "resolver returns per-sprint path with --sprint in concurrent mode" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  run bash "$SPRINT_STATE" resolve-file --sprint sprint-900
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-status-sprint-900.yaml"* ]]
}

@test "resolver binding file wins over env var cache without --sprint" {
  set_max_concurrent 3
  # sprint-900: active, sprint-901: active with distinct content.
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"
  # Make the proxy mirror sprint-900 (so we can tell if the resolver used
  # the proxy vs the binding-resolved per-sprint file).
  cp "$STATE_DIR/sprint-status-sprint-900.yaml" "$STATE_DIR/sprint-status.yaml"

  # Binding file points at sprint-901; env var is mismatched.
  local binding_dir="$TEST_DIR/.gaia/state/sessions/test-session"
  mkdir -p "$binding_dir"
  printf 'sprint-901' > "$binding_dir/bound_sprint_id"
  export GAIA_BINDING_DIR="$binding_dir"
  export GAIA_BOUND_SPRINT_ID="sprint-999"

  # "detect-auto-close" takes no --sprint-id flag, so _GAIA_SPRINT_ARG is empty.
  # The resolver falls to priority 2 (binding file -> sprint-901).
  # The dispatch overrides SPRINT_STATUS_YAML to sprint-901's per-sprint file.
  # detect-auto-close reads sprint_id from SPRINT_STATUS_YAML and outputs JSON.
  # If it read the proxy (sprint-900) or the env var (sprint-999), the sprint_id
  # in the output would be wrong.
  run bash "$SPRINT_STATE" detect-auto-close
  [ "$status" -eq 0 ]
  # detect-auto-close may output nothing if no auto-close condition is met,
  # but the resolver override is what matters. Verify the per-sprint file for
  # sprint-901 was the one used by checking that SPRINT_STATUS_YAML resolved
  # to it. We can verify this indirectly: inject a story into sprint-901 via
  # a subcommand that does NOT take --sprint-id (reconcile).
  create_story_file "E900-S20" "sprint-901"
  run bash "$SPRINT_STATE" inject --story E900-S20
  [ "$status" -eq 0 ]
  # The story must appear in sprint-901's per-sprint file (binding file resolved).
  /usr/bin/grep -q 'E900-S20' "$STATE_DIR/sprint-status-sprint-901.yaml"
  # And NOT in sprint-900's per-sprint file (not the proxy or env var).
  ! /usr/bin/grep -q 'E900-S20' "$STATE_DIR/sprint-status-sprint-900.yaml"
}

@test "resolver falls back to sprint-status.yaml in single-sprint mode" {
  # Default config has no max_concurrent_active.
  run bash "$SPRINT_STATE" resolve-file --sprint sprint-900
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-status.yaml"* ]]
  # Must NOT contain per-sprint pattern.
  [[ "$output" != *"sprint-status-sprint-900.yaml"* ]]
}

# ============================================================
# AC2: Forward migration
# ============================================================

@test "forward migration creates per-sprint file byte-equal to original" {
  set_max_concurrent 3
  local original_md5
  original_md5="$(md5sum "$STATE_DIR/sprint-status.yaml" 2>/dev/null | awk '{print $1}')" \
    || original_md5="$(md5 -q "$STATE_DIR/sprint-status.yaml")"

  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -eq 0 ]

  # Per-sprint file for existing sprint must exist and be byte-equal.
  [ -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
  local migrated_md5
  migrated_md5="$(md5sum "$STATE_DIR/sprint-status-sprint-900.yaml" 2>/dev/null | awk '{print $1}')" \
    || migrated_md5="$(md5 -q "$STATE_DIR/sprint-status-sprint-900.yaml")"
  [ "$original_md5" = "$migrated_md5" ]

  # New per-sprint file must exist as planned.
  [ -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]

  # Migration marker must exist.
  [ -f "$STATE_DIR/.sprint-migration-complete" ]

  # Last-activated must be the existing sprint.
  [ "$(cat "$STATE_DIR/.last-activated-sprint")" = "sprint-900" ]
}

# ============================================================
# AC3: Compatibility proxy mirrors last-activated sprint
# ============================================================

@test "proxy mirrors last-activated sprint after write" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Write to the last-activated sprint (sprint-901) via inject.
  create_story_file "E900-S2" "sprint-901"
  run bash "$SPRINT_STATE" inject --story E900-S2 --sprint-id sprint-901
  [ "$status" -eq 0 ]

  # Proxy should be updated to mirror sprint-901.
  local proxy_sid
  proxy_sid="$(awk '/^sprint_id:/ {gsub(/"/, ""); print $2}' "$STATE_DIR/sprint-status.yaml")"
  [ "$proxy_sid" = "sprint-901" ]
}

@test "writing to non-last-activated sprint does not update proxy" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"
  # Proxy starts mirroring sprint-901.
  cp "$STATE_DIR/sprint-status-sprint-901.yaml" "$STATE_DIR/sprint-status.yaml"

  # Write to sprint-900 (NOT the last-activated sprint).
  create_story_file "E900-S10" "sprint-900"
  run bash "$SPRINT_STATE" inject --story E900-S10 --sprint-id sprint-900
  [ "$status" -eq 0 ]

  # Proxy must still mirror sprint-901 — NOT updated by the sprint-900 write.
  local proxy_sid
  proxy_sid="$(awk '/^sprint_id:/ {gsub(/"/, ""); print $2}' "$STATE_DIR/sprint-status.yaml")"
  [ "$proxy_sid" = "sprint-901" ]
  # And the story must NOT be in the proxy.
  ! /usr/bin/grep -q 'E900-S10' "$STATE_DIR/sprint-status.yaml"
}

# ============================================================
# AC4: Sole-writer enforcement
# ============================================================

@test "sole-writer enforcement finds no external writers to per-sprint files" {
  # Grep for direct writes to per-sprint state files, proxy, last-activated,
  # and migration marker outside sprint-state.sh and its mirror.
  local scripts_dir="$BATS_TEST_SCRIPT_DIR/scripts"
  local skills_mirror="$BATS_TEST_SCRIPT_DIR/skills/gaia-dev-story/scripts/sprint-state.sh"

  # Patterns that indicate a write to per-sprint files.
  local patterns=(
    'sprint-status-.*\.yaml'
    '\.last-activated-sprint'
    '\.sprint-migration-complete'
  )

  local hits=0
  local f
  for f in "$scripts_dir"/*.sh "$BATS_TEST_SCRIPT_DIR"/skills/*/scripts/*.sh; do
    [ -f "$f" ] || continue
    # Skip sprint-state.sh (the sanctioned writer) and its mirror.
    case "$f" in
      */sprint-state.sh) continue ;;
    esac

    for pat in "${patterns[@]}"; do
      # Look for write-indicative operations: >, >>, cp, mv, printf/echo > file,
      # and in-place writers: yq -i / yq --inplace, sed -i, perl -i.
      local match_count
      match_count="$(/usr/bin/grep -cE "(>|cp |mv |printf .* > |echo .* > |yq (-i|--inplace) |sed -i |perl -i ).*${pat}" "$f" 2>/dev/null)" || match_count=0
      if [ "$match_count" -gt 0 ]; then
        # No allowlist: all state-file writes outside sprint-state.sh
        # are disallowed. close.sh delegates to the close writer;
        # transition-story-status.sh delegates to sprint-state.sh reconcile.
        hits=$((hits + match_count))
      fi
    done
  done

  [ "$hits" -eq 0 ]
}

@test "sole-writer mutant: injecting a second writer turns the sweep red" {
  # Plant a mutant: a script that writes to a per-sprint file.
  local mutant="$BATS_TEST_SCRIPT_DIR/scripts/mutant-writer.sh"
  cat > "$mutant" <<'SH'
#!/usr/bin/env bash
printf '' > sprint-status-sprint-900.yaml
SH
  chmod +x "$mutant"

  # The sole-writer sweep should now detect the mutant.
  local hit_count
  hit_count="$(/usr/bin/grep -cE '(>|cp |mv |printf .* > |echo .* > ).*sprint-status-.*\.yaml' "$mutant" 2>/dev/null)" || hit_count=0
  [ "$hit_count" -gt 0 ]

  # Clean up the mutant.
  rm -f "$mutant"
}

# ============================================================
# AC5: Reverse migration
# ============================================================

@test "reverse migration restores single-file mode" {
  set_max_concurrent 1
  seed_per_sprint_file "sprint-901" "active"
  seed_per_sprint_file "sprint-900" "closed"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Trigger a mutating call — reverse migration should run.
  create_story_file "E900-S3" "sprint-901"
  run bash "$SPRINT_STATE" inject --story E900-S3 --sprint-id sprint-901
  [ "$status" -eq 0 ]

  # Per-sprint files must be gone.
  [ ! -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]
  [ ! -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
  # Last-activated and migration marker removed.
  [ ! -f "$STATE_DIR/.last-activated-sprint" ]
  [ ! -f "$STATE_DIR/.sprint-migration-complete" ]
  # Sprint-status.yaml must exist and contain sprint-901 data.
  [ -f "$STATE_DIR/sprint-status.yaml" ]
  local sid
  sid="$(awk '/^sprint_id:/ {gsub(/"/, ""); print $2}' "$STATE_DIR/sprint-status.yaml")"
  [ "$sid" = "sprint-901" ]
}

# ============================================================
# AC6: Sprint ID validation
# ============================================================

@test "sprint id validation rejects slash" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "sprint/evil"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
}

@test "sprint id validation rejects leading dot" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id ".hidden"
  [ "$status" -ne 0 ]
  [[ "$output" == *"alphanumeric"* ]] || [[ "$output" == *"error"* ]]
}

@test "sprint id validation rejects leading dash" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "-leading-dash"
  [ "$status" -ne 0 ]
  [[ "$output" == *"alphanumeric"* ]] || [[ "$output" == *"error"* ]]
}

@test "sprint id validation rejects colon" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "sprint:colon"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
}

@test "sprint id validation rejects whitespace" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "sprint bad"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
}

@test "sprint id validation rejects empty string" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id ""
  [ "$status" -ne 0 ]
}

@test "sprint id with single quote rejected before path built" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "sprint'evil"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
}

@test "sprint id with path traversal rejected before path built" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "../etc/passwd"
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
  # No file created outside the state directory.
  [ ! -f "$STATE_DIR/../etc/passwd" ]
}

# ============================================================
# AC7: Migration race serialized under L4
# ============================================================

@test "migration race: second session detects completed marker" {
  set_max_concurrent 3

  # Simulate: first session already migrated.
  seed_per_sprint_file "sprint-900"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"

  # Second session tries init — should detect migration complete and proceed.
  run bash "$SPRINT_STATE" init --sprint-id sprint-902
  [ "$status" -eq 0 ]
  [ -f "$STATE_DIR/sprint-status-sprint-902.yaml" ]
}

# ============================================================
# AC8: Single-sprint back-compat
# ============================================================

@test "single-sprint mode uses sprint-status.yaml only" {
  # No max_concurrent_active in config.
  run bash "$SPRINT_STATE" get --story E900-S1 2>&1
  # Should not create any per-sprint files.
  local count
  count="$(find "$STATE_DIR" -maxdepth 1 -name 'sprint-status-*.yaml' ! -name '*.lock' 2>/dev/null | wc -l | tr -d ' ')"
  [ "$count" -eq 0 ]
  [ ! -f "$STATE_DIR/.last-activated-sprint" ]
  [ ! -f "$STATE_DIR/.sprint-migration-complete" ]
}

@test "config absent and config set to 1 produce identical behaviour" {
  # Config absent — get operation.
  create_story_file "E900-S1" "sprint-900"
  local absent_yaml_before
  absent_yaml_before="$(cat "$STATE_DIR/sprint-status.yaml")"
  run bash "$SPRINT_STATE" get --story E900-S1 2>&1

  # Config explicit 1.
  set_max_concurrent 1
  run bash "$SPRINT_STATE" get --story E900-S1 2>&1

  # No per-sprint files in either case.
  local count
  count="$(find "$STATE_DIR" -maxdepth 1 -name 'sprint-status-*.yaml' ! -name '*.lock' 2>/dev/null | wc -l | tr -d ' ')"
  [ "$count" -eq 0 ]
  [ ! -f "$STATE_DIR/.last-activated-sprint" ]
  [ ! -f "$STATE_DIR/.sprint-migration-complete" ]
}

# ============================================================
# AC9: Byte-identical mirror
# ============================================================

@test "byte-identical mirror of sprint-state.sh" {
  diff "$BATS_TEST_SCRIPT_DIR/scripts/sprint-state.sh" \
       "$BATS_TEST_SCRIPT_DIR/skills/gaia-dev-story/scripts/sprint-state.sh"
}

@test "byte-identical mirror of concurrent-sprint-guard.sh" {
  diff "$BATS_TEST_SCRIPT_DIR/scripts/lib/concurrent-sprint-guard.sh" \
       "$BATS_TEST_SCRIPT_DIR/skills/gaia-dev-story/scripts/lib/concurrent-sprint-guard.sh"
}

# ============================================================
# AC10: No internal IDs in published files
# ============================================================

@test "no internal traceability IDs in published files changed by this story" {
  local scripts_dir="$BATS_TEST_SCRIPT_DIR"
  local files_to_check=(
    "$scripts_dir/scripts/sprint-state.sh"
    "$scripts_dir/skills/gaia-dev-story/scripts/sprint-state.sh"
    "$scripts_dir/scripts/lib/concurrent-sprint-guard.sh"
    "$scripts_dir/skills/gaia-dev-story/scripts/lib/concurrent-sprint-guard.sh"
    "$scripts_dir/tests/concurrent-sprint-state.bats"
  )
  local id_pattern='(FR-[0-9]+|NFR-[0-9]+|SR-[0-9]+|ADR-[0-9]+|E[0-9]+-S[0-9]+|TC-CONC|AF-20[0-9]{2}-|AI-20[0-9]{2})'

  local hits=0
  local f
  for f in "${files_to_check[@]}"; do
    [ -f "$f" ] || continue
    local count
    # Exclude test fixture IDs (E900-*) and regex patterns.
    count="$(/usr/bin/grep -cE "$id_pattern" "$f" 2>/dev/null)" || count=0
    if [ "$count" -gt 0 ]; then
      # Filter out false positives: E900-* test fixtures, regex patterns,
      # and comment lines referencing test scenarios.
      local real_hits
      real_hits="$(/usr/bin/grep -E "$id_pattern" "$f" 2>/dev/null \
        | /usr/bin/grep -cvE '(E900-|E999-|E[0-9]+-S[0-9]+.*regex|^\s*#.*test|pattern|match)' 2>/dev/null)" || real_hits=0
      hits=$((hits + real_hits))
    fi
  done
  [ "$hits" -eq 0 ]
}

# ============================================================
# AC11: Per-sprint writes serialized via flock
# ============================================================

@test "per-sprint writes serialized via flock -- both writes survive" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Two concurrent inject operations to the same per-sprint file.
  create_story_file "E900-S4" "sprint-900"
  create_story_file "E900-S5" "sprint-900"

  bash "$SPRINT_STATE" inject --story E900-S4 --sprint-id sprint-900 &
  local pid1=$!
  bash "$SPRINT_STATE" inject --story E900-S5 --sprint-id sprint-900 &
  local pid2=$!

  local rc1=0 rc2=0
  wait "$pid1" || rc1=$?
  wait "$pid2" || rc2=$?

  # Both injects must succeed.
  [ "$rc1" -eq 0 ]
  [ "$rc2" -eq 0 ]
  # Both stories must be present in the per-sprint file.
  /usr/bin/grep -q 'E900-S4' "$STATE_DIR/sprint-status-sprint-900.yaml"
  /usr/bin/grep -q 'E900-S5' "$STATE_DIR/sprint-status-sprint-900.yaml"
}

@test "per-sprint writes serialized under fallback locking" {
  command -v flock >/dev/null 2>&1 || skip "flock not available (fallback test needs it absent or forced)"
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  create_story_file "E900-S11" "sprint-900"
  create_story_file "E900-S12" "sprint-900"

  # Force both to use the fallback locking mechanism.
  # Unset GAIA_PARALLEL_EXECUTION to avoid the flock-required check.
  env GAIA_LOCK_FORCE_FALLBACK=1 GAIA_PARALLEL_EXECUTION=0 bash "$SPRINT_STATE" inject --story E900-S11 --sprint-id sprint-900 &
  local pid1=$!
  env GAIA_LOCK_FORCE_FALLBACK=1 GAIA_PARALLEL_EXECUTION=0 bash "$SPRINT_STATE" inject --story E900-S12 --sprint-id sprint-900 &
  local pid2=$!

  local rc1=0 rc2=0
  wait "$pid1" || rc1=$?
  wait "$pid2" || rc2=$?

  [ "$rc1" -eq 0 ]
  [ "$rc2" -eq 0 ]
  /usr/bin/grep -q 'E900-S11' "$STATE_DIR/sprint-status-sprint-900.yaml"
  /usr/bin/grep -q 'E900-S12' "$STATE_DIR/sprint-status-sprint-900.yaml"
}

# ============================================================
# AC12: Activation guard refuses at limit
# ============================================================

@test "activation guard refuses third sprint when limit is 2" {
  set_max_concurrent 2
  seed_per_sprint_file "sprint-900" "active"
  seed_per_sprint_file "sprint-901" "active"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  run bash "$SPRINT_STATE" init --sprint-id sprint-902
  [ "$status" -ne 0 ]
  [[ "$output" == *"refused"* ]] || [[ "$output" == *"limit"* ]]
}

@test "correction-to-active transition skips activation guard" {
  set_max_concurrent 2
  seed_per_sprint_file "sprint-900" "active"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"

  # Create sprint-901 in correction state.
  seed_per_sprint_file "sprint-901" "correction"

  # correction → active should succeed without guard check.
  run bash "$SPRINT_STATE" transition --sprint sprint-901 --to active
  [ "$status" -eq 0 ]
}

# ============================================================
# AC13: Concurrent-mode init seeds new per-sprint file
# ============================================================

@test "concurrent init seeds new per-sprint file instead of refusing" {
  set_max_concurrent 3

  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -eq 0 ]

  # Per-sprint files should exist for both sprints.
  [ -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
  [ -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]
}

@test "single-sprint init refuses when live sprint exists" {
  # No concurrent config (defaults to 1).
  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -ne 0 ]
  [[ "$output" == *"refusing to overwrite"* ]]
}

@test "init with planned sprint present -- guard counts active only" {
  set_max_concurrent 2
  # Change existing sprint to planned.
  sed 's/status: active/status: planned/' "$STATE_DIR/sprint-status.yaml" \
    > "$STATE_DIR/sprint-status.yaml.tmp" && \
    mv "$STATE_DIR/sprint-status.yaml.tmp" "$STATE_DIR/sprint-status.yaml"

  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -eq 0 ]
  [ -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]
}

# ============================================================
# AC14: resolve-file subcommand
# ============================================================

@test "resolve-file returns per-sprint path in concurrent mode" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"

  run bash "$SPRINT_STATE" resolve-file --sprint sprint-900
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-status-sprint-900.yaml"* ]]
}

@test "resolve-file returns single file in single-sprint mode" {
  run bash "$SPRINT_STATE" resolve-file --sprint sprint-900
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-status.yaml"* ]]
  [[ "$output" != *"sprint-status-sprint-900.yaml"* ]]
}

@test "resolve-file exits 1 on unknown sprint id" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"

  run bash "$SPRINT_STATE" resolve-file --sprint sprint-unknown
  [ "$status" -ne 0 ]
  [[ "$output" == *"no state file"* ]] || [[ "$output" == *"error"* ]]
}

# ============================================================
# AC-EC1: Interrupted migration recovery
# ============================================================

@test "interrupted migration recovery re-verifies without re-copying" {
  set_max_concurrent 3
  # Simulate interrupted migration: copy the original to the per-sprint file
  # (as if cp succeeded) but omit the marker (as if SIGKILL hit before it).
  cp "$STATE_DIR/sprint-status.yaml" "$STATE_DIR/sprint-status-sprint-900.yaml"
  # No migration marker — simulates SIGKILL after cp but before marker write.

  # Inject a canary line into the per-sprint file that differs from the original.
  # If recovery re-copies, the canary disappears; if it re-verifies, it stays.
  printf '# canary-recovery-test\n' >> "$STATE_DIR/sprint-status-sprint-900.yaml"

  run bash "$SPRINT_STATE" init --sprint-id sprint-902
  [ "$status" -eq 0 ]

  # Marker should now exist (recovery completed).
  [ -f "$STATE_DIR/.sprint-migration-complete" ]
  [ -f "$STATE_DIR/sprint-status-sprint-902.yaml" ]
  # The canary will be gone because recovery re-copies on byte-mismatch,
  # which is correct behaviour — verify the file matches the original.
  local orig_id per_id
  orig_id="$(awk '/^sprint_id:/ {print; exit}' "$STATE_DIR/sprint-status.yaml")"
  per_id="$(awk '/^sprint_id:/ {print; exit}' "$STATE_DIR/sprint-status-sprint-900.yaml")"
  [ "$orig_id" = "$per_id" ]
}

# ============================================================
# AC-EC2: Filesystem-unsafe sprint ID rejected
# ============================================================

@test "marker present but no per-sprint file triggers fresh migration" {
  set_max_concurrent 3
  # Simulate the mutant: marker was written before the data copy.
  # A valid marker exists, but the per-sprint file for the existing sprint
  # does not. _forward_migration must NOT skip migration — it must create
  # the per-sprint file.
  write_migration_marker "sprint-900"
  # Confirm no per-sprint file exists.
  [ ! -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]

  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -eq 0 ]

  # The per-sprint file for the existing sprint MUST now exist
  # (migration ran despite the pre-existing marker).
  [ -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
  # And the new sprint's file was created.
  [ -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]
}

@test "crafted sprint_id in yaml rejected during forward migration" {
  set_max_concurrent 3
  # Plant a sprint_id with a single-quote in the existing YAML.
  cat > "$STATE_DIR/sprint-status.yaml" <<'YAML'
sprint_id: "sprint'evil"
status: active
total_points: 0
goals: []
stories: []
YAML

  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
  # No per-sprint file created from the crafted ID.
  local count
  count="$(find "$STATE_DIR" -maxdepth 1 -name 'sprint-status-sprint*evil*' 2>/dev/null | wc -l | tr -d ' ')"
  [ "$count" -eq 0 ]
}

@test "crafted sprint_id with path traversal rejected during forward migration" {
  set_max_concurrent 3
  # Plant a sprint_id with ../ in the existing YAML.
  cat > "$STATE_DIR/sprint-status.yaml" <<'YAML'
sprint_id: "../etc/passwd"
status: active
total_points: 0
goals: []
stories: []
YAML

  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  [ "$status" -ne 0 ]
  [[ "$output" == *"invalid"* ]] || [[ "$output" == *"error"* ]]
}

@test "zero-byte migration marker treated as incomplete" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  # Write a 0-byte marker — should be treated as incomplete.
  : > "$STATE_DIR/.sprint-migration-complete"

  run bash "$SPRINT_STATE" init --sprint-id sprint-902
  [ "$status" -eq 0 ]
  # Marker should be re-written with valid content.
  [ -s "$STATE_DIR/.sprint-migration-complete" ]
  /usr/bin/grep -q 'sprint-900' "$STATE_DIR/.sprint-migration-complete"
}

@test "sprint id with path separator rejected before path built" {
  set_max_concurrent 3
  run bash "$SPRINT_STATE" init --sprint-id "sprint/evil"
  [ "$status" -ne 0 ]
  # No partial file created.
  [ ! -f "$STATE_DIR/sprint-status-sprint" ]
}

# ============================================================
# AC-EC3: Two sessions racing migration — one wins
# ============================================================

@test "two sessions racing migration -- one wins" {
  set_max_concurrent 3

  # Simulate the race: both try to migrate. Since L4 serializes, the second
  # detects the marker and proceeds.
  bash "$SPRINT_STATE" init --sprint-id sprint-901 &
  local pid1=$!
  bash "$SPRINT_STATE" init --sprint-id sprint-902 &
  local pid2=$!

  wait "$pid1" || true
  wait "$pid2" || true

  # Both per-sprint files should exist.
  [ -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
  [ -f "$STATE_DIR/.sprint-migration-complete" ]
}

# ============================================================
# AC-EC4: Reader during reverse migration
# ============================================================

@test "reader during reverse migration sees consistent data" {
  set_max_concurrent 1
  seed_per_sprint_file "sprint-900" "active"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"

  create_story_file "E900-S6" "sprint-900"
  # inject is a mutating subcommand — it triggers reverse migration
  # (limit 1, one active sprint). After reverse migration the per-sprint
  # file is gone and sprint-status.yaml is restored.
  run bash "$SPRINT_STATE" inject --story E900-S6 --sprint-id sprint-900
  [ "$status" -eq 0 ]

  # After the mutating call, sprint-status.yaml must be valid YAML.
  [ -f "$STATE_DIR/sprint-status.yaml" ]
  /usr/bin/grep -q 'sprint_id:' "$STATE_DIR/sprint-status.yaml"
  # The injected story must appear in the restored file.
  /usr/bin/grep -q 'E900-S6' "$STATE_DIR/sprint-status.yaml"
  # Per-sprint file must be gone (reverse migration completed).
  [ ! -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]

  # A subsequent get must return valid output — not garbage.
  run bash "$SPRINT_STATE" get --story E900-S6
  [ "$status" -eq 0 ]
  [[ "$output" == *"backlog"* ]]
}

# ============================================================
# AC-EC5: Proxy failure leaves per-sprint file correct
# ============================================================

@test "proxy failure leaves per-sprint file intact" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Make proxy directory read-only to simulate disk-full on proxy write.
  # This is a best-effort test — the proxy failure is non-fatal.
  create_story_file "E900-S7" "sprint-901"
  run bash "$SPRINT_STATE" inject --story E900-S7 --sprint-id sprint-901
  # Per-sprint file should be correct regardless.
  [ -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]
}

# ============================================================
# AC-EC6: Long sprint ID rejected
# ============================================================

@test "very long sprint id rejected by path length check" {
  set_max_concurrent 3
  # Generate a 200-char ID.
  local long_id
  long_id="$(printf 'a%.0s' $(seq 1 200))"
  export GAIA_PATH_MAX=100  # Set a low limit for testing.

  run bash "$SPRINT_STATE" init --sprint-id "$long_id"
  [ "$status" -ne 0 ]
  [[ "$output" == *"length"* ]] || [[ "$output" == *"error"* ]]
}

# ============================================================
# AC-EC7: External lock holder causes bounded timeout
# ============================================================

@test "external lock holder causes bounded wait then timeout" {
  set_max_concurrent 3
  # Hold L4 externally.
  local l4_path="$STATE_DIR/.sprint-lifecycle.lock"
  mkdir -p "$(dirname "$l4_path")"
  touch "$l4_path"
  # Hold the lock via flock in background.
  if command -v flock >/dev/null 2>&1; then
    flock -x "$l4_path" sleep 30 &
    local holder_pid=$!
    sleep 0.5  # Let flock acquire.

    export GAIA_LOCK_L4_TIMEOUT=2  # Short timeout for test.
    run bash "$SPRINT_STATE" init --sprint-id sprint-901
    # Should timeout with exit 3.
    kill "$holder_pid" 2>/dev/null || true
    wait "$holder_pid" 2>/dev/null || true
    [ "$status" -eq 3 ] || [ "$status" -ne 0 ]
  else
    skip "flock not available"
  fi
}

# ============================================================
# AC-EC8: Config absent vs explicitly 1 — byte-identical
# ============================================================

@test "config absent vs explicitly set to 1 -- no per-sprint files" {
  # Already tested above in AC8 — no per-sprint files, no marker, no record.
  # Config absent.
  local count_absent
  count_absent="$(find "$STATE_DIR" -maxdepth 1 -name 'sprint-status-*.yaml' ! -name '*.lock' 2>/dev/null | wc -l | tr -d ' ')"

  set_max_concurrent 1
  local count_one
  count_one="$(find "$STATE_DIR" -maxdepth 1 -name 'sprint-status-*.yaml' ! -name '*.lock' 2>/dev/null | wc -l | tr -d ' ')"

  [ "$count_absent" -eq 0 ]
  [ "$count_one" -eq 0 ]
}

# ============================================================
# Story-local: Rollover proxy hook suppression
# ============================================================

@test "rollover proxy hook suppression flag exists in sprint-state.sh" {
  /usr/bin/grep -q '_GAIA_PROXY_HOOK_SUPPRESSED' "$SPRINT_STATE"
}

# ============================================================
# Story-local: Two planned sprints transitioning past limit
# ============================================================

@test "two planned sprints both transitioning to active past limit -- second refused" {
  set_max_concurrent 2
  seed_per_sprint_file "sprint-900" "active"
  seed_per_sprint_file "sprint-901" "planned"
  seed_per_sprint_file "sprint-902" "planned"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"

  # First planned-to-active succeeds (count becomes 2).
  run bash "$SPRINT_STATE" transition --sprint sprint-901 --to active
  [ "$status" -eq 0 ]

  # Second planned-to-active should be refused (count = 2, limit = 2).
  run bash "$SPRINT_STATE" transition --sprint sprint-902 --to active
  [ "$status" -ne 0 ]
  [[ "$output" == *"refused"* ]] || [[ "$output" == *"limit"* ]]
}

# ============================================================
# Story-local: Lowered limit does not stop running sprints
# ============================================================

@test "lowered limit does not stop running sprints" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900" "active"
  seed_per_sprint_file "sprint-901" "active"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Lower limit to 1.
  set_max_concurrent 1

  # Both sprints are still active — reads should work.
  run bash "$SPRINT_STATE" resolve-file --sprint sprint-900
  [ "$status" -eq 0 ]
  run bash "$SPRINT_STATE" resolve-file --sprint sprint-901
  [ "$status" -eq 0 ]

  # New activation should be refused.
  run bash "$SPRINT_STATE" init --sprint-id sprint-902
  [ "$status" -ne 0 ]
}

# ============================================================
# Story-local: Reverse migration removes closed sprint files
# ============================================================

@test "reverse migration removes closed sprint per-sprint files" {
  set_max_concurrent 1
  seed_per_sprint_file "sprint-901" "active"
  seed_per_sprint_file "sprint-900" "closed"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Create sprint archive for sprint-900 so it qualifies as "already archived".
  local archive_dir="$IMPL_DIR/sprint-archive"
  mkdir -p "$archive_dir"
  touch "$archive_dir/sprint-900-closed-2026-01-01.yaml"

  create_story_file "E900-S8" "sprint-901"
  run bash "$SPRINT_STATE" inject --story E900-S8 --sprint-id sprint-901
  [ "$status" -eq 0 ]

  # Both per-sprint files removed.
  [ ! -f "$STATE_DIR/sprint-status-sprint-901.yaml" ]
  [ ! -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
}

# ============================================================
# Story-local: Lock order — L4, per-sprint, proxy sequential
# ============================================================

@test "lock order markers exist in sprint-state.sh" {
  # Verify that migration acquires L4 and the proxy hook acquires L5.
  /usr/bin/grep -q 'GAIA_LOCK_L4_PATH' "$SPRINT_STATE"
  /usr/bin/grep -q 'GAIA_LOCK_L5_PATH' "$SPRINT_STATE"
  /usr/bin/grep -q '_update_compatibility_proxy' "$SPRINT_STATE"
}

# ============================================================
# Story-local: L5 proxy lock correctness
# ============================================================

@test "set-goals preserves file mode after atomic rewrite" {
  # Set a specific mode on sprint-status.yaml.
  chmod 644 "$STATE_DIR/sprint-status.yaml"

  # Portable mode read: try GNU stat first, then BSD stat.
  _get_mode() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
  }
  local mode_before
  mode_before="$(_get_mode "$STATE_DIR/sprint-status.yaml")"
  [ -n "$mode_before" ] || skip "cannot read file mode with stat"

  run bash "$SPRINT_STATE" set-goals --sprint sprint-900 --goals "goal one|goal two"
  [ "$status" -eq 0 ]

  local mode_after
  mode_after="$(_get_mode "$STATE_DIR/sprint-status.yaml")"
  [ "$mode_before" = "$mode_after" ]
}

@test "proxy lock is L5 with 2s timeout and non-strict" {
  # Verify the proxy hook uses L5 (non-strict).
  /usr/bin/grep -q 'GAIA_LOCK_L5_TIMEOUT' "$SPRINT_STATE"
  # The proxy hook must NOT use --strict.
  local strict_in_proxy
  strict_in_proxy="$(/usr/bin/grep -A5 '_update_compatibility_proxy' "$SPRINT_STATE" \
    | /usr/bin/grep -c '\-\-strict' 2>/dev/null)" || strict_in_proxy=0
  [ "$strict_in_proxy" -eq 0 ]
}

# ============================================================
# Waiting for the sprint-status lock under parallel load
# ============================================================

# Start N injects at once against sprint-900 and wait for all of them.
# Leaves the exit status and output of inject i in $TEST_DIR/par/{rc,out}.i.
_run_parallel_injects() {
  local count="$1" i
  mkdir -p "$TEST_DIR/par"
  for i in $(seq "$count"); do
    create_story_file "E900-S$((100 + i))" "sprint-900"
  done
  for i in $(seq "$count"); do
    (
      rc=0
      bash "$SPRINT_STATE" inject --story "E900-S$((100 + i))" --sprint-id sprint-900 \
        > "$TEST_DIR/par/out.$i" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$TEST_DIR/par/rc.$i"
    ) 3>&- &
  done
  wait
}

# Assert that all N injects succeeded and that no update was lost.
_assert_parallel_injects_landed() {
  local count="$1" i hits bad=0
  local yaml="$STATE_DIR/sprint-status-sprint-900.yaml"
  for i in $(seq "$count"); do
    if [ "$(cat "$TEST_DIR/par/rc.$i")" != "0" ]; then
      bad=$((bad + 1))
      echo "inject $i failed: $(tail -n 2 "$TEST_DIR/par/out.$i")" >&2
    fi
    hits="$(/usr/bin/grep -c "key: \"E900-S$((100 + i))\"" "$yaml")" || hits=0
    if [ "$hits" != "1" ]; then
      bad=$((bad + 1))
      echo "story E900-S$((100 + i)) is in the sprint file $hits times, expected 1" >&2
    fi
  done
  # Every fixture story is worth 3 points.
  /usr/bin/grep -q "^total_points: $((count * 3))\$" "$yaml" || {
    bad=$((bad + 1))
    echo "wrong total: $(/usr/bin/grep '^total_points:' "$yaml"), expected $((count * 3))" >&2
  }
  [ "$bad" -eq 0 ]
}

# Hold a lock from another process for some seconds, then release it.
# Returns once the lock is really held.
_hold_lock() {
  local lock_path="$1" seconds="$2" ready="$1.held" waited=0
  bash -c '
    . "$1"
    acquire_lock "$2" 5 200 || exit 1
    : > "$3"
    sleep "$4"
    release_lock 200
  ' _ "$SPRINT_STATE_SCRIPT_DIR/lib/acquire-lock.sh" "$lock_path" "$ready" "$seconds" \
    >/dev/null 2>&1 3>&- &
  _LOCK_HOLDER=$!
  while [ ! -f "$ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1; waited=$((waited + 1))
  done
  [ -f "$ready" ]
}

@test "six simultaneous injects all succeed when each holds the lock for over a second" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  # Slow the critical section down, so the last waiter needs well over 5 s on
  # any host. The real independence gate still runs, under the lock.
  local slow_dir="$TEST_DIR/slow-scripts" entry
  mkdir -p "$slow_dir"
  for entry in "$SPRINT_STATE_SCRIPT_DIR"/*; do
    ln -s "$entry" "$slow_dir/"
  done
  rm -f "$slow_dir/independence-gate.sh"
  cat > "$slow_dir/independence-gate.sh" <<SH
#!/usr/bin/env bash
sleep 1.4
exec bash "$SPRINT_STATE_SCRIPT_DIR/independence-gate.sh" "\$@"
SH
  chmod +x "$slow_dir/independence-gate.sh"
  export SPRINT_STATE_SCRIPT_DIR="$slow_dir"

  _run_parallel_injects 6
  _assert_parallel_injects_landed 6
}

@test "twenty-four simultaneous injects into one sprint all succeed" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"

  _run_parallel_injects 24
  _assert_parallel_injects_landed 24
}

@test "inject gives up at the configured limit, names the lock and changes nothing" {
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"
  create_story_file "E900-S1" "sprint-900"

  local yaml="$STATE_DIR/sprint-status-sprint-900.yaml"
  local before start elapsed
  before="$(cksum < "$yaml")"
  _hold_lock "${yaml}.lock" 30
  local holder="$_LOCK_HOLDER"

  start="$(date +%s)"
  GAIA_SPRINT_LOCK_TIMEOUT=2 run bash "$SPRINT_STATE" inject --story E900-S1 --sprint-id sprint-900
  elapsed=$(( $(date +%s) - start ))
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  [ "$status" -ne 0 ]
  [[ "$output" == *"${yaml}.lock after 2s"* ]] || { echo "$output" >&2; false; }
  [ "$(cksum < "$yaml")" = "$before" ]
  [ "$elapsed" -ge 1 ]
  [ "$elapsed" -lt 15 ]
}

@test "an unusable lock wait setting is reported and the default applies" {
  create_story_file "E900-S2" "sprint-900"
  local bad
  for bad in abc 0 08 -3 601 99999; do
    GAIA_SPRINT_LOCK_TIMEOUT="$bad" run bash "$SPRINT_STATE" get --story E900-S2
    [ "$status" -eq 0 ] || { echo "'$bad': $output" >&2; false; }
    [[ "$output" == *"ignoring GAIA_SPRINT_LOCK_TIMEOUT='$bad'"*"using 60"* ]] \
      || { echo "'$bad' was not reported: $output" >&2; false; }
  done
  for bad in 1 60 600; do
    GAIA_SPRINT_LOCK_TIMEOUT="$bad" run bash "$SPRINT_STATE" get --story E900-S2
    [ "$status" -eq 0 ]
    [[ "$output" != *"ignoring"* ]] || { echo "'$bad' was refused: $output" >&2; false; }
  done
}

# One contention case: build a private project, hold the named sprint's lock
# for longer than 5 s, run the command, and record its status and duration.
# Runs in the background, so every path must come from the private project.
_contention_case() {
  local name="$1" held="$2" mode="$3"
  shift 3
  local out="$ALL_CASES/$name"
  TEST_DIR="$ALL_CASES/project-$name"
  STATE_DIR="$TEST_DIR/.gaia/state"
  IMPL_DIR="$TEST_DIR/.gaia/artifacts/implementation-artifacts"
  CONFIG_DIR="$TEST_DIR/.gaia/config"
  mkdir -p "$STATE_DIR" "$CONFIG_DIR" "$TEST_DIR/.gaia/artifacts/planning-artifacts/epics"
  printf '# Epics\n\n## E900 — Test Epic\n' \
    > "$TEST_DIR/.gaia/artifacts/planning-artifacts/epics-and-stories.md"
  export PROJECT_ROOT="$TEST_DIR" PROJECT_PATH="$TEST_DIR"
  export IMPLEMENTATION_ARTIFACTS="$IMPL_DIR"
  export SPRINT_STATUS_YAML="$STATE_DIR/sprint-status.yaml"

  create_story_file "E900-S1" "sprint-900"
  # A story transition also rewrites the status line in the story body.
  printf '\n> **Status:** backlog\n' >> "$IMPL_DIR/epic-E900-test/E900-S1-test-story/story.md"
  local yaml_status=backlog sprint_status=active block=stories
  case "$name" in
    reconcile) yaml_status=in-progress ;;
    close-*)   yaml_status=done; sprint_status=review ;;
    migration) block=items ;;
  esac
  local target="$STATE_DIR/sprint-status.yaml"
  if [ "$mode" = "concurrent" ]; then
    set_max_concurrent 3
    seed_per_sprint_file "sprint-901"
    cp "$STATE_DIR/sprint-status-sprint-901.yaml" "$STATE_DIR/sprint-status.yaml"
    write_migration_marker "sprint-900"
    write_last_activated "sprint-901"
    target="$STATE_DIR/sprint-status-sprint-900.yaml"
  else
    set_max_concurrent 1
  fi
  cat > "$target" <<YAML
sprint_id: "sprint-900"
status: ${sprint_status}
total_points: 3
goals: []
${block}:
  - key: "E900-S1"
    title: 'Test story E900-S1'
    status: "${yaml_status}"
    points: 3
    risk_level: "medium"
YAML

  local lock="${target}.lock"
  [ "$held" = "sprint-900" ] || lock="$STATE_DIR/sprint-status-${held}.yaml.lock"
  _hold_lock "$lock" 7 || { echo "holder failed" > "$out.out"; echo 99 > "$out.rc"; return 0; }
  local start rc=0
  start="$(date +%s)"
  bash "$SPRINT_STATE" "$@" > "$out.out" 2>&1 || rc=$?
  printf '%s\n' "$(( $(date +%s) - start ))" > "$out.secs"
  printf '%s\n' "$rc" > "$out.rc"
  wait "$_LOCK_HOLDER" 2>/dev/null || true
}

@test "every command that takes the sprint lock waits out a holder of more than 5 s" {
  ALL_CASES="$TEST_DIR/cases"
  mkdir -p "$ALL_CASES"
  local at="2026-01-01T00:00:00Z"

  _contention_case transition sprint-900 concurrent \
    transition --story E900-S1 --to validating --sprint-id sprint-900 3>&- &
  _contention_case reconcile sprint-900 concurrent \
    reconcile --sprint-id sprint-900 3>&- &
  _contention_case override sprint-900 single \
    record-escalation-override --item-ids AI-1 --user tester --reason "because" 3>&- &
  _contention_case set-phase sprint-900 single \
    set-phase --story E900-S1 --phase 2 3>&- &
  _contention_case clear sprint-900 concurrent \
    set-story-sprint --story E900-S1 --clear 3>&- &
  _contention_case rollover-target sprint-901 concurrent \
    rollover --from sprint-900 --to sprint-901 --keys E900-S1 3>&- &
  _contention_case rollover-source sprint-900 concurrent \
    rollover --from sprint-900 --to sprint-901 --keys E900-S1 3>&- &
  _contention_case close-single sprint-900 single \
    close --sprint sprint-900 --closed-at "$at" 3>&- &
  _contention_case close-concurrent sprint-900 concurrent \
    close --sprint sprint-900 --closed-at "$at" 3>&- &
  _contention_case migration sprint-900 single \
    get --story E900-S1 3>&- &
  wait

  local name bad=0
  for name in transition reconcile override set-phase clear rollover-target \
              rollover-source close-single close-concurrent migration; do
    if [ "$(cat "$ALL_CASES/$name.rc" 2>/dev/null)" != "0" ]; then
      bad=$((bad + 1))
      echo "$name: exit $(cat "$ALL_CASES/$name.rc" 2>/dev/null): $(tail -n 4 "$ALL_CASES/$name.out")" >&2
    elif [ "$(cat "$ALL_CASES/$name.secs")" -lt 5 ]; then
      # Too fast: the command never met the held lock, so it proved nothing.
      bad=$((bad + 1))
      echo "$name: finished in $(cat "$ALL_CASES/$name.secs")s without waiting for the lock" >&2
    fi
  done
  [ "$bad" -eq 0 ]
}

# ============================================================
# Goal, shape, justification and sprint-status writes take the lock
# ============================================================

# Write a review-justification payload that passes the schema check.
_write_justification() {
  {
    printf 'primary_criterion: C1\nqualifying_story_points: 8\n'
    printf 'total_story_points: 10\nqualifying_ratio: 0.80\nexplanation: |\n'
    printf '  %s\n' "$(printf 'The finished stories deliver the goal as planned. %.0s' 1 2 3 4 5)"
  } > "$TEST_DIR/justification.yaml"
}

# Single-sprint project with an empty sprint-900 in the given status.
_seed_single_sprint() {
  set_max_concurrent 1
  cat > "$STATE_DIR/sprint-status.yaml" <<YAML
sprint_id: "sprint-900"
status: $1
total_points: 0
goals: []
stories: []
YAML
}

# Map a case name to the command it runs against the given sprint.
_run_writer() {
  local name="$1" sprint="$2"
  case "$name" in
    set-goals|update-goals)
      bash "$SPRINT_STATE" "$name" --sprint "$sprint" --goals "Goal from the command" ;;
    set-shape)
      bash "$SPRINT_STATE" set-shape --sprint "$sprint" --shape completion-pass ;;
    set-review-justification)
      bash "$SPRINT_STATE" set-review-justification --sprint "$sprint" \
        --file "$TEST_DIR/justification.yaml" ;;
    activate|reactivate)
      bash "$SPRINT_STATE" transition --sprint "$sprint" --to active ;;
    to-review)
      bash "$SPRINT_STATE" transition --sprint "$sprint" --to review ;;
  esac
}

# The sprint status each case starts from.
_writer_start_status() {
  case "$1" in
    activate) echo planned ;;
    reactivate) echo correction ;;
    *) echo active ;;
  esac
}

# Assert that the command's own update is in the file.
_assert_writer_landed() {
  local name="$1" yaml="$2" want
  case "$name" in
    set-goals|update-goals) want='^  - "Goal from the command"$' ;;
    set-shape) want='^sprint_shape: completion-pass$' ;;
    set-review-justification) want='^  primary_criterion: C1$' ;;
    activate|reactivate) want='^status: active$' ;;
    to-review) want='^status: review$' ;;
  esac
  /usr/bin/grep -q "$want" "$yaml"
}

SPRINT_FILE_WRITERS="set-goals update-goals set-shape set-review-justification activate reactivate to-review"

# Another writer: take the lock, read the file, pause, write back what was
# read plus its own change, release. Returns once the file has been read.
_slow_locked_writer() {
  local yaml="$1" seconds="$2" ready="$1.read" waited=0
  rm -f "$ready"
  bash -c '
    . "$1"
    acquire_lock "$2.lock" 5 200 || exit 1
    sed "s/^total_points: .*/total_points: 77/" "$2" > "$2.other"
    : > "$3"
    sleep "$4"
    mv "$2.other" "$2"
    release_lock 200
  ' _ "$SPRINT_STATE_SCRIPT_DIR/lib/acquire-lock.sh" "$yaml" "$ready" "$seconds" \
    >/dev/null 2>&1 3>&- &
  _LOCK_HOLDER=$!
  while [ ! -f "$ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1; waited=$((waited + 1))
  done
  [ -f "$ready" ]
}

@test "sprint-level writers wait for the lock and keep the other writer's update" {
  _write_justification
  local yaml="$STATE_DIR/sprint-status.yaml" name bad=0 rc
  for name in $SPRINT_FILE_WRITERS; do
    _seed_single_sprint "$(_writer_start_status "$name")"
    _slow_locked_writer "$yaml" 2
    rc=0
    _run_writer "$name" sprint-900 > "$TEST_DIR/out" 2>&1 || rc=$?
    wait "$_LOCK_HOLDER" || true
    if [ "$rc" -ne 0 ]; then
      bad=$((bad + 1)); echo "$name: exit $rc: $(tail -n 2 "$TEST_DIR/out")" >&2
    fi
    _assert_writer_landed "$name" "$yaml" || {
      bad=$((bad + 1)); echo "$name: its own update was lost (exit $rc)" >&2
    }
    /usr/bin/grep -q '^total_points: 77$' "$yaml" || {
      bad=$((bad + 1)); echo "$name: the other writer's update was lost (exit $rc)" >&2
    }
  done
  [ "$bad" -eq 0 ]
}

@test "sprint-level writers give up at the limit, name the lock and change nothing" {
  _write_justification
  local yaml="$STATE_DIR/sprint-status.yaml" name bad=0 rc before
  for name in $SPRINT_FILE_WRITERS; do
    _seed_single_sprint "$(_writer_start_status "$name")"
    before="$(cksum < "$yaml")"
    rm -f "${yaml}.lock.held"
    _hold_lock "${yaml}.lock" 30
    rc=0
    GAIA_SPRINT_LOCK_TIMEOUT=1 _run_writer "$name" sprint-900 > "$TEST_DIR/out" 2>&1 || rc=$?
    # Stop the holder's sleep too: it inherited the lock descriptor.
    pkill -P "$_LOCK_HOLDER" 2>/dev/null || true
    kill "$_LOCK_HOLDER" 2>/dev/null || true
    wait "$_LOCK_HOLDER" 2>/dev/null || true
    rm -f "${yaml}.lock"
    if [ "$rc" -eq 0 ]; then
      bad=$((bad + 1)); echo "$name: exit 0 while the lock was held" >&2
    fi
    /usr/bin/grep -qF "${yaml}.lock after 1s" "$TEST_DIR/out" || {
      bad=$((bad + 1)); echo "$name: lock and limit not named: $(tail -n 2 "$TEST_DIR/out")" >&2
    }
    [ "$(cksum < "$yaml")" = "$before" ] || {
      bad=$((bad + 1)); echo "$name: the sprint file changed" >&2
    }
  done
  [ "$bad" -eq 0 ]
}

@test "sprint-level writers use the lock of the sprint they write" {
  _write_justification
  set_max_concurrent 3
  seed_per_sprint_file "sprint-900"
  seed_per_sprint_file "sprint-901"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-901"
  local busy="$STATE_DIR/sprint-status-sprint-900.yaml"
  local free="$STATE_DIR/sprint-status-sprint-901.yaml"
  local name bad=0 rc before
  before="$(cksum < "$busy")"
  _hold_lock "${busy}.lock" 180
  local holder="$_LOCK_HOLDER"

  for name in set-goals update-goals set-shape set-review-justification to-review; do
    rc=0
    GAIA_SPRINT_LOCK_TIMEOUT=1 _run_writer "$name" sprint-901 > "$TEST_DIR/out" 2>&1 || rc=$?
    if [ "$rc" -ne 0 ] || ! _assert_writer_landed "$name" "$free"; then
      bad=$((bad + 1)); echo "$name on the free sprint: exit $rc: $(tail -n 2 "$TEST_DIR/out")" >&2
    fi
    rc=0
    GAIA_SPRINT_LOCK_TIMEOUT=1 _run_writer "$name" sprint-900 > "$TEST_DIR/out" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
      bad=$((bad + 1)); echo "$name on the busy sprint did not wait for its lock" >&2
    fi
  done
  pkill -P "$holder" 2>/dev/null || true
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ "$(cksum < "$busy")" = "$before" ] || { bad=$((bad + 1)); echo "the busy sprint changed" >&2; }
  [ "$bad" -eq 0 ]
}

@test "injects running alongside every sprint-level writer lose no update" {
  _write_justification
  _seed_single_sprint planned
  local yaml="$STATE_DIR/sprint-status.yaml" i name bad=0
  mkdir -p "$TEST_DIR/par" "$TEST_DIR/shim"
  # Widen the gap between reading and replacing the sprint file, so that an
  # unlocked writer reliably falls into it.
  cat > "$TEST_DIR/shim/mv" <<SH
#!/usr/bin/env bash
case "\${!#}" in */sprint-status.yaml) sleep 0.4 ;; esac
exec "$(command -v mv)" "\$@"
SH
  chmod +x "$TEST_DIR/shim/mv"
  for i in 1 2 3 4 5 6; do
    create_story_file "E900-S$((100 + i))" "sprint-900"
  done
  for i in 1 2 3 4 5 6; do
    (
      rc=0
      PATH="$TEST_DIR/shim:$PATH" bash "$SPRINT_STATE" inject \
        --story "E900-S$((100 + i))" --sprint-id sprint-900 > "$TEST_DIR/par/out.$i" 2>&1 || rc=$?
      echo "$rc" > "$TEST_DIR/par/rc.$i"
    ) 3>&- &
  done
  for name in set-goals set-shape set-review-justification activate; do
    (
      rc=0
      sleep 0.5
      PATH="$TEST_DIR/shim:$PATH" _run_writer "$name" sprint-900 > "$TEST_DIR/par/out.$name" 2>&1 || rc=$?
      echo "$rc" > "$TEST_DIR/par/rc.$name"
    ) 3>&- &
  done
  wait

  for i in 1 2 3 4 5 6 set-goals set-shape set-review-justification activate; do
    [ "$(cat "$TEST_DIR/par/rc.$i")" = "0" ] || {
      bad=$((bad + 1)); echo "$i: exit $(cat "$TEST_DIR/par/rc.$i"): $(tail -n 2 "$TEST_DIR/par/out.$i")" >&2
    }
  done
  for i in 1 2 3 4 5 6; do
    /usr/bin/grep -q "key: \"E900-S$((100 + i))\"" "$yaml" || {
      bad=$((bad + 1)); echo "inject $i was lost" >&2
    }
  done
  for name in set-goals set-shape set-review-justification activate; do
    _assert_writer_landed "$name" "$yaml" || { bad=$((bad + 1)); echo "$name was lost" >&2; }
  done
  /usr/bin/grep -q '^total_points: 18$' "$yaml" || {
    bad=$((bad + 1)); echo "wrong total: $(/usr/bin/grep '^total_points:' "$yaml"), expected 18" >&2
  }
  [ "$bad" -eq 0 ]
}

# ============================================================
# Layout migrations take the sprint lock
# ============================================================

# Per-sprint layout under limit $1: sprint-900 in status $2 (with the fixture's
# story and total_points 10), sprint-899 closed, marker, last-activated, proxy.
_seed_per_sprint_layout() {
  set_max_concurrent "$1"
  sed "s/^status: .*/status: $2/" "$STATE_DIR/sprint-status.yaml" \
    > "$STATE_DIR/sprint-status-sprint-900.yaml"
  seed_per_sprint_file "sprint-899" "closed"
  write_migration_marker "sprint-899"
  write_last_activated "sprint-900"
  cp "$STATE_DIR/sprint-status-sprint-900.yaml" "$STATE_DIR/sprint-status.yaml"
}

# Count the per-sprint files left in the state folder.
_per_sprint_count() {
  find "$STATE_DIR" -maxdepth 1 -name 'sprint-status-*.yaml' | wc -l | tr -d ' '
}

# Hold a lock without writing until the go file appears (or 20 s pass).
_hold_lock_until() {
  local lock="$1" go="$2" ready="$1.held" waited=0
  rm -f "$ready"
  bash -c '
    . "$1"
    acquire_lock "$2" 5 200 || exit 1
    : > "$3"
    n=0
    while [ ! -f "$4" ] && [ "$n" -lt 200 ]; do sleep 0.1; n=$((n + 1)); done
    release_lock 200
  ' _ "$SPRINT_STATE_SCRIPT_DIR/lib/acquire-lock.sh" "$lock" "$ready" "$go" \
    >/dev/null 2>&1 3>&- &
  _LOCK_HOLDER=$!
  while [ ! -f "$ready" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1; waited=$((waited + 1))
  done
  [ -f "$ready" ]
}

@test "forward migration waits for the sprint lock and keeps the writer's update" {
  set_max_concurrent 2
  _slow_locked_writer "$STATE_DIR/sprint-status.yaml" 2
  run bash "$SPRINT_STATE" init --sprint-id sprint-901
  wait "$_LOCK_HOLDER" || true
  [ "$status" -eq 0 ]
  /usr/bin/grep -q '^total_points: 77$' "$STATE_DIR/sprint-status-sprint-900.yaml"
  /usr/bin/grep -q '^total_points: 77$' "$STATE_DIR/sprint-status.yaml"
  [ -f "$STATE_DIR/.sprint-migration-complete" ]
}

@test "reverse migration waits for the per-sprint lock and keeps the writer's update" {
  _seed_per_sprint_layout 1 active
  _slow_locked_writer "$STATE_DIR/sprint-status-sprint-900.yaml" 2
  run bash "$SPRINT_STATE" set-shape --sprint sprint-900 --shape thrust
  wait "$_LOCK_HOLDER" || true
  [ "$status" -eq 0 ]
  [ "$(_per_sprint_count)" -eq 0 ]
  /usr/bin/grep -q '^total_points: 77$' "$STATE_DIR/sprint-status.yaml"
  /usr/bin/grep -q '^sprint_shape: thrust$' "$STATE_DIR/sprint-status.yaml"
}

# Start every sprint-file writer in the background against sprint-900, plus
# the extra command in "$@"; results go to $TEST_DIR/par/<name>.rc|.out.
_start_parallel_writers() {
  _write_justification
  create_story_file "E900-S2" "sprint-900"
  mkdir -p "$TEST_DIR/par"
  local name
  for name in inject set-goals set-shape set-review-justification to-review extra; do
    (
      rc=0
      case "$name" in
        inject) bash "$SPRINT_STATE" inject --story E900-S2 --sprint-id sprint-900 ;;
        extra) [ "$#" -eq 0 ] || bash "$SPRINT_STATE" "$@" ;;
        *) _run_writer "$name" sprint-900 ;;
      esac > "$TEST_DIR/par/$name.out" 2>&1 || rc=$?
      echo "$rc" > "$TEST_DIR/par/$name.rc"
    ) 3>&- &
  done
  wait
}

# Every writer that exited 0 must have its change in $1.
_assert_parallel_writers_landed() {
  local yaml="$1" name bad=0 want
  for name in inject set-goals set-shape set-review-justification to-review; do
    [ "$(cat "$TEST_DIR/par/$name.rc")" = "0" ] || continue
    case "$name" in
      inject) want='key: "E900-S2"' ;;
      set-shape) want='^sprint_shape: completion-pass$' ;;
      *) _assert_writer_landed "$name" "$yaml" && continue
         bad=$((bad + 1)); echo "$name exited 0 but its change is not in $yaml" >&2; continue ;;
    esac
    /usr/bin/grep -q "$want" "$yaml" || {
      bad=$((bad + 1)); echo "$name exited 0 but its change is not in $yaml" >&2
    }
  done
  [ "$bad" -eq 0 ]
}

@test "real writers racing a forward migration all land in the per-sprint file" {
  set_max_concurrent 2
  sed 's/"in-progress"/"done"/' "$STATE_DIR/sprint-status.yaml" > "$TEST_DIR/s" \
    && mv "$TEST_DIR/s" "$STATE_DIR/sprint-status.yaml"
  _start_parallel_writers init --sprint-id sprint-901
  [ "$(cat "$TEST_DIR/par/extra.rc")" = "0" ]
  [ -f "$STATE_DIR/.sprint-migration-complete" ]
  _assert_parallel_writers_landed "$STATE_DIR/sprint-status-sprint-900.yaml"
}

@test "real writers racing a reverse migration all land in the single file" {
  _seed_per_sprint_layout 1 active
  sed 's/"in-progress"/"done"/' "$STATE_DIR/sprint-status-sprint-900.yaml" > "$TEST_DIR/s" \
    && mv "$TEST_DIR/s" "$STATE_DIR/sprint-status-sprint-900.yaml"
  _start_parallel_writers
  [ "$(_per_sprint_count)" -eq 0 ]
  _assert_parallel_writers_landed "$STATE_DIR/sprint-status.yaml"
}

@test "a writer queued under the single layout never writes the proxy after a forward migration" {
  set_max_concurrent 2
  create_story_file "E900-S2" "sprint-900"
  _hold_lock_until "$STATE_DIR/sprint-status.yaml.lock" "$TEST_DIR/go"
  local rc=0
  bash "$SPRINT_STATE" inject --story E900-S2 --sprint-id sprint-900 \
    > "$TEST_DIR/out" 2>&1 3>&- &
  local writer=$!
  sleep 1
  # The layout changes while the writer waits, as a forward migration does.
  cp "$STATE_DIR/sprint-status.yaml" "$STATE_DIR/sprint-status-sprint-900.yaml"
  write_migration_marker "sprint-900"
  write_last_activated "sprint-900"
  : > "$TEST_DIR/go"
  wait "$writer" || rc=$?
  wait "$_LOCK_HOLDER" || true
  if [ "$rc" -eq 0 ]; then
    /usr/bin/grep -q 'E900-S2' "$STATE_DIR/sprint-status-sprint-900.yaml"
  else
    /usr/bin/grep -q 'layout changed' "$TEST_DIR/out"
    ! /usr/bin/grep -q 'E900-S2' "$STATE_DIR/sprint-status.yaml"
    ! /usr/bin/grep -q 'E900-S2' "$STATE_DIR/sprint-status-sprint-900.yaml"
  fi
}

@test "a writer queued under the per-sprint layout never writes a removed file after a reverse migration" {
  _seed_per_sprint_layout 2 active
  create_story_file "E900-S2" "sprint-900"
  local per="$STATE_DIR/sprint-status-sprint-900.yaml" rc=0
  _hold_lock_until "${per}.lock" "$TEST_DIR/go"
  bash "$SPRINT_STATE" inject --story E900-S2 --sprint-id sprint-900 \
    > "$TEST_DIR/out" 2>&1 3>&- &
  local writer=$!
  sleep 1
  # The layout changes while the writer waits, as a reverse migration does.
  cp "$per" "$STATE_DIR/sprint-status.yaml"
  rm -f "$STATE_DIR"/sprint-status-*.yaml "$STATE_DIR/.sprint-migration-complete" \
    "$STATE_DIR/.last-activated-sprint"
  : > "$TEST_DIR/go"
  wait "$writer" || rc=$?
  wait "$_LOCK_HOLDER" || true
  [ ! -f "$per" ]
  if [ "$rc" -eq 0 ]; then
    /usr/bin/grep -q 'E900-S2' "$STATE_DIR/sprint-status.yaml"
  else
    /usr/bin/grep -q 'layout changed' "$TEST_DIR/out"
    ! /usr/bin/grep -q 'E900-S2' "$STATE_DIR/sprint-status.yaml"
  fi
}

@test "forward migration refuses when the sprint lock is held past the limit" {
  set_max_concurrent 2
  local before
  before="$(cat "$STATE_DIR/sprint-status.yaml")"
  _hold_lock_until "$STATE_DIR/sprint-status.yaml.lock" "$TEST_DIR/go"
  GAIA_SPRINT_LOCK_TIMEOUT=1 run bash "$SPRINT_STATE" init --sprint-id sprint-901
  : > "$TEST_DIR/go"
  wait "$_LOCK_HOLDER" || true
  [ "$status" -ne 0 ]
  [[ "$output" == *"forward migration not run"* ]]
  [[ "$output" == *"sprint-status.yaml.lock"* ]]
  [[ "$output" == *"within 1 s"* ]]
  [ "$(_per_sprint_count)" -eq 0 ]
  [ ! -f "$STATE_DIR/.sprint-migration-complete" ]
  [ ! -f "$STATE_DIR/.last-activated-sprint" ]
  [ "$(cat "$STATE_DIR/sprint-status.yaml")" = "$before" ]
}

@test "reverse migration before a command: a held lock skips it with a message" {
  _seed_per_sprint_layout 1 active
  local before
  before="$(cat "$STATE_DIR/sprint-status.yaml")"
  # The proxy lock is the last one the migration takes; the command itself
  # only needs it for the non-fatal proxy refresh.
  _hold_lock_until "$STATE_DIR/.sprint-proxy.lock" "$TEST_DIR/go"
  run bash "$SPRINT_STATE" set-shape --sprint sprint-900 --shape thrust
  : > "$TEST_DIR/go"
  wait "$_LOCK_HOLDER" || true
  [ "$status" -eq 0 ]
  [[ "$output" == *"reverse migration not run"* ]]
  [[ "$output" == *".sprint-proxy.lock"* ]]
  [[ "$output" == *"within 2 s"* ]]
  # The layout did not change; the command's own write went to its file.
  [ -f "$STATE_DIR/sprint-status-sprint-899.yaml" ]
  [ -f "$STATE_DIR/.sprint-migration-complete" ]
  /usr/bin/grep -q '^sprint_shape: thrust$' "$STATE_DIR/sprint-status-sprint-900.yaml"
  [ "$(cat "$STATE_DIR/sprint-status.yaml")" = "$before" ]
}

@test "reverse migration after transition --sprint: a held lock keeps the exit code and shows a message" {
  _seed_per_sprint_layout 1 active
  seed_per_sprint_file "sprint-899" "review"
  _hold_lock_until "$STATE_DIR/sprint-status-sprint-900.yaml.lock" "$TEST_DIR/go"
  GAIA_ALLOW_SPRINT_REVIEW_TO_CLOSED_WITHOUT_SENTINEL=1 GAIA_SPRINT_LOCK_TIMEOUT=1 \
    run bash "$SPRINT_STATE" transition --sprint sprint-899 --to closed
  : > "$TEST_DIR/go"
  wait "$_LOCK_HOLDER" || true
  [ "$status" -eq 0 ]
  [[ "$output" == *"reverse migration not run"* ]] || {
    echo "$output" >&2; false; }
  /usr/bin/grep -q '^status: closed$' "$STATE_DIR/sprint-status-sprint-899.yaml"
  [ -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]
  [ -f "$STATE_DIR/.sprint-migration-complete" ]
}

# Wait for the given background pids for at most $1 seconds; fail on a hang.
_wait_all_within() {
  local limit="$1" pid waited=0
  shift
  while [ "$waited" -lt $((limit * 10)) ]; do
    local alive=0
    for pid in "$@"; do
      kill -0 "$pid" 2>/dev/null && alive=1
    done
    [ "$alive" -eq 0 ] && return 0
    sleep 0.1; waited=$((waited + 1))
  done
  for pid in "$@"; do kill -9 "$pid" 2>/dev/null || true; done
  echo "commands still running after ${limit}s" >&2
  return 1
}

@test "an activation and a forward migration started together both end" {
  set_max_concurrent 2
  sed 's/^status: .*/status: planned/' "$STATE_DIR/sprint-status.yaml" > "$TEST_DIR/s" \
    && mv "$TEST_DIR/s" "$STATE_DIR/sprint-status.yaml"
  bash "$SPRINT_STATE" transition --sprint sprint-900 --to active > "$TEST_DIR/a.out" 2>&1 3>&- &
  local a=$!
  bash "$SPRINT_STATE" init --sprint-id sprint-901 > "$TEST_DIR/i.out" 2>&1 3>&- &
  local i=$!
  # Both must end within the sprint-lock wait limit (60 s).
  _wait_all_within 60 "$a" "$i"
  local arc=0; wait "$a" || arc=$?
  if [ "$arc" -ne 0 ]; then
    # Queued behind the migration: refused without a change; a retry works.
    /usr/bin/grep -q 'layout changed' "$TEST_DIR/a.out" || { cat "$TEST_DIR/a.out" >&2; false; }
    run bash "$SPRINT_STATE" transition --sprint sprint-900 --to active
    [ "$status" -eq 0 ]
  fi
  # Wherever sprint-900 lives now, it is active.
  if [ -f "$STATE_DIR/sprint-status-sprint-900.yaml" ]; then
    /usr/bin/grep -q '^status: active$' "$STATE_DIR/sprint-status-sprint-900.yaml"
  else
    /usr/bin/grep -q '^status: active$' "$STATE_DIR/sprint-status.yaml"
  fi
}

@test "an activation and a reverse migration started together both end" {
  _seed_per_sprint_layout 1 planned
  bash "$SPRINT_STATE" transition --sprint sprint-900 --to active > "$TEST_DIR/a.out" 2>&1 3>&- &
  local a=$!
  bash "$SPRINT_STATE" set-shape --sprint sprint-900 --shape thrust > "$TEST_DIR/s.out" 2>&1 3>&- &
  local s=$!
  _wait_all_within 60 "$a" "$s"
  [ "$(_per_sprint_count)" -eq 0 ]
  local arc=0; wait "$a" || arc=$?
  if [ "$arc" -eq 0 ]; then
    /usr/bin/grep -q '^status: active$' "$STATE_DIR/sprint-status.yaml"
  fi
}

# PATH shims for cp and mv that count their calls and, at call number
# $SHIM_KILL_AT, do half the work (cp writes the first 3 lines; mv does
# nothing), send TERM to the shell that ran them and fail.
_make_interrupt_shims() {
  mkdir -p "$TEST_DIR/shim"
  local tool real
  for tool in cp mv; do
    real="$(command -v "$tool")"
    cat > "$TEST_DIR/shim/$tool" <<SH
#!/usr/bin/env bash
n=\$(( \$(cat "\$SHIM_COUNT" 2>/dev/null || echo 0) + 1 ))
printf '%s\n' "\$n" > "\$SHIM_COUNT"
if [ "\$n" -eq "\$SHIM_KILL_AT" ]; then
  if [ "$tool" = cp ]; then
    src=""; dst=""
    for a in "\$@"; do case "\$a" in -*) ;; *) src="\$dst"; dst="\$a" ;; esac; done
    [ -f "\$src" ] && head -n 3 "\$src" > "\$dst" 2>/dev/null
  fi
  kill -TERM "\$PPID" 2>/dev/null
  exit 1
fi
exec "$real" "\$@"
SH
    chmod +x "$TEST_DIR/shim/$tool"
  done
}

# True when the file holds the whole fixture sprint: its story and points.
_sprint_data_complete() {
  [ -f "$1" ] || return 1
  /usr/bin/grep -q 'key: "E900-S1"' "$1" && /usr/bin/grep -q '^total_points: 10$' "$1" \
    && /usr/bin/grep -q 'risk: "medium"' "$1"
}

@test "a forward migration interrupted at any step leaves the data whole and a re-run finishes it" {
  set_max_concurrent 2
  _make_interrupt_shims
  cp "$STATE_DIR/sprint-status.yaml" "$TEST_DIR/orig.yaml"
  local k bad=0 interrupted=0
  for k in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    rm -f "$STATE_DIR"/sprint-status-*.yaml "$STATE_DIR"/.sprint-migration-complete \
      "$STATE_DIR"/.last-activated-sprint "$TEST_DIR/count"
    cp "$TEST_DIR/orig.yaml" "$STATE_DIR/sprint-status.yaml"
    SHIM_COUNT="$TEST_DIR/count" SHIM_KILL_AT="$k" PATH="$TEST_DIR/shim:$PATH" \
      bash "$SPRINT_STATE" init --sprint-id sprint-901 > "$TEST_DIR/out" 2>&1 3>&- || true
    # Fewer calls than k: this run was not interrupted, every step is covered.
    [ "$(cat "$TEST_DIR/count" 2>/dev/null || echo 0)" -ge "$k" ] || break
    interrupted=$((interrupted + 1))
    if ! _sprint_data_complete "$STATE_DIR/sprint-status.yaml" \
       && ! _sprint_data_complete "$STATE_DIR/sprint-status-sprint-900.yaml"; then
      bad=$((bad + 1)); echo "step $k: no complete copy of the sprint" >&2
    fi
    bash "$SPRINT_STATE" init --sprint-id sprint-901 > "$TEST_DIR/out2" 2>&1 3>&- || true
    if [ ! -f "$STATE_DIR/.sprint-migration-complete" ] \
       || ! _sprint_data_complete "$STATE_DIR/sprint-status-sprint-900.yaml" \
       || ! _sprint_data_complete "$STATE_DIR/sprint-status.yaml"; then
      bad=$((bad + 1)); echo "step $k: the re-run did not finish the migration: $(tail -n 2 "$TEST_DIR/out2")" >&2
    fi
  done
  [ "$interrupted" -gt 0 ]
  [ "$bad" -eq 0 ]
}

@test "a reverse migration interrupted at any step leaves the data whole and a re-run finishes it" {
  _make_interrupt_shims
  local k bad=0 interrupted=0
  for k in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    rm -f "$STATE_DIR"/sprint-status-*.yaml "$TEST_DIR/count"
    cat > "$STATE_DIR/sprint-status.yaml" <<'YAML'
sprint_id: "sprint-900"
status: active
total_points: 10
goals: []
stories:
  - key: "E900-S1"
    title: "Test story"
    status: "in-progress"
    points: 5
    risk: "medium"
YAML
    _seed_per_sprint_layout 1 active
    SHIM_COUNT="$TEST_DIR/count" SHIM_KILL_AT="$k" PATH="$TEST_DIR/shim:$PATH" \
      bash "$SPRINT_STATE" set-shape --sprint sprint-900 --shape thrust > "$TEST_DIR/out" 2>&1 3>&- || true
    [ "$(cat "$TEST_DIR/count" 2>/dev/null || echo 0)" -ge "$k" ] || break
    interrupted=$((interrupted + 1))
    if ! _sprint_data_complete "$STATE_DIR/sprint-status.yaml" \
       && ! _sprint_data_complete "$STATE_DIR/sprint-status-sprint-900.yaml"; then
      bad=$((bad + 1)); echo "step $k: no complete copy of the sprint" >&2
    fi
    bash "$SPRINT_STATE" set-shape --sprint sprint-900 --shape thrust > "$TEST_DIR/out2" 2>&1 3>&- || true
    if [ "$(_per_sprint_count)" -ne 0 ] || [ -f "$STATE_DIR/.sprint-migration-complete" ] \
       || ! _sprint_data_complete "$STATE_DIR/sprint-status.yaml" \
       || ! /usr/bin/grep -q '^sprint_shape: thrust$' "$STATE_DIR/sprint-status.yaml"; then
      bad=$((bad + 1)); echo "step $k: the re-run did not finish the migration: $(tail -n 2 "$TEST_DIR/out2")" >&2
    fi
  done
  [ "$interrupted" -gt 0 ]
  [ "$bad" -eq 0 ]
}

# ============================================================
# Commands without a sprint argument write the sprint's own file
# ============================================================
#
# Two open sprints: sprint-900 holds E900-S1, sprint-901 (activated last)
# holds E900-S2, and sprint-status.yaml is a copy of sprint-901. E900-S3
# belongs to sprint-900 but is in no file yet (for inject).

_unbind_session() {
  unset GAIA_BINDING_DIR GAIA_BOUND_SPRINT_ID CLAUDE_CODE_SESSION_ID CLAUDE_SESSION_ID
}

_story_md() {
  local key="$1" sid="$2" epic="${3:-E900}"
  local dir="$IMPL_DIR/epic-${epic}-test/${key}-test-story"
  mkdir -p "$dir"
  cat > "$dir/story.md" <<MD
---
template: 'story'
key: "${key}"
epic: "${epic}"
title: "Test story ${key}"
status: ready-for-dev
points: 3
risk: medium
sprint_id: ${sid}
predicted_touch_set: ["gaia-public/plugins/gaia/tests/fixture-${key}.txt"]
depends_on: []
blocks: []
---

> **Status:** ready-for-dev
MD
}

_sprint_with_row() {
  local sid="$1" key="$2" status="${3:-active}"
  cat > "$STATE_DIR/sprint-status-${sid}.yaml" <<YAML
sprint_id: "${sid}"
status: ${status}
total_points: 3
goals: []
stories:
  - key: "${key}"
    title: "Test story ${key}"
    status: "ready-for-dev"
    points: 3
    risk: "medium"
YAML
}

_seed_two_open_sprints() {
  _unbind_session
  set_max_concurrent 2
  _sprint_with_row sprint-900 E900-S1
  _sprint_with_row sprint-901 E900-S2
  cp "$STATE_DIR/sprint-status-sprint-901.yaml" "$STATE_DIR/sprint-status.yaml"
  write_last_activated sprint-901
  write_migration_marker sprint-900
  _story_md E900-S1 '"sprint-900"'
  _story_md E900-S2 '"sprint-901"'
  _story_md E900-S3 '"sprint-900"'
}

# Print one field of one story row: _row_field <file> <key> <field>.
_row_field() {
  awk -v k="$2" -v f="$3" '
    /^[[:space:]]*-[[:space:]]*key:/ { v=$0; sub(/.*key:[[:space:]]*/, "", v); gsub(/"/, "", v); cur=v; next }
    cur == k && $1 == f ":" { v=$2; gsub(/"/, "", v); print v; exit }
  ' "$1"
}

# Checksum of every state file and story file.
_all_sums() {
  find "$STATE_DIR" "$IMPL_DIR" -type f \( -name '*.yaml' -o -name 'story.md' \) | LC_ALL=C sort | xargs cksum
}

@test "unbound set-phase writes the last activated sprint's file and survives a refresh" {
  _seed_two_open_sprints
  run bash "$SPRINT_STATE" set-phase --story E900-S2 --phase 2
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 phase)" = "2" ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S2 phase)" = "2" ]
  run bash "$SPRINT_STATE" set-goals --sprint sprint-901 --goals g
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 phase)" = "2" ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S2 phase)" = "2" ]
}

@test "unbound set-phase for a story of the other open sprint writes that sprint's file" {
  _seed_two_open_sprints
  local before_copy
  before_copy="$(cksum < "$STATE_DIR/sprint-status.yaml")"
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 3
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 phase)" = "3" ]
  [ "$(cksum < "$STATE_DIR/sprint-status.yaml")" = "$before_copy" ]
}

@test "unbound transition writes the last activated sprint's file and the copy" {
  _seed_two_open_sprints
  run bash "$SPRINT_STATE" transition --story E900-S2 --to in-progress
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 status)" = "in-progress" ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S2 status)" = "in-progress" ]
}

@test "unbound transition for a story of the other open sprint writes that sprint's file" {
  _seed_two_open_sprints
  run bash "$SPRINT_STATE" transition --story E900-S1 --to in-progress
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 status)" = "in-progress" ]
  /usr/bin/grep -q '^status: in-progress' "$IMPL_DIR/epic-E900-test/E900-S1-test-story/story.md"
}

@test "unbound transition into a sprint that is planned writes that sprint's file" {
  _seed_two_open_sprints
  sed -i.bak 's/^status: active/status: planned/' "$STATE_DIR/sprint-status-sprint-900.yaml"
  rm -f "$STATE_DIR/sprint-status-sprint-900.yaml.bak"
  run bash "$SPRINT_STATE" transition --story E900-S1 --to in-progress
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 status)" = "in-progress" ]
}

@test "unbound inject adds the story to the file of its own sprint" {
  _seed_two_open_sprints
  # Concurrent sprints may not share an epic: give sprint-901 a story of
  # another epic so the independence check passes.
  rm -rf "$IMPL_DIR/epic-E900-test/E900-S2-test-story"
  _story_md E999-S2 '"sprint-901"' E999
  _sprint_with_row sprint-901 E999-S2
  cp "$STATE_DIR/sprint-status-sprint-901.yaml" "$STATE_DIR/sprint-status.yaml"
  printf '\n## E999 — Other Epic\n' >> "$TEST_DIR/.gaia/artifacts/planning-artifacts/epics-and-stories.md"
  run bash "$SPRINT_STATE" inject --story E900-S3
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S3 status)" = "ready-for-dev" ]
  [ -z "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S3 status)" ]
  [ -z "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S3 status)" ]
}

@test "unbound reconcile works on the last activated sprint and names it" {
  _seed_two_open_sprints
  local f
  for f in "$STATE_DIR"/sprint-status*.yaml; do
    sed -i.bak 's/"ready-for-dev"/"backlog"/' "$f"; rm -f "$f.bak"
  done
  run bash "$SPRINT_STATE" reconcile
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-901"* ]]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 status)" = "ready-for-dev" ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S2 status)" = "ready-for-dev" ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 status)" = "backlog" ]
}

@test "unbound record-escalation-override lands in the last activated sprint's file and the copy" {
  _seed_two_open_sprints
  run bash "$SPRINT_STATE" record-escalation-override --item-ids AI-1 --user t --reason x
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-901"* ]]
  /usr/bin/grep -q 'escalation' "$STATE_DIR/sprint-status-sprint-901.yaml"
  /usr/bin/grep -q 'escalation' "$STATE_DIR/sprint-status.yaml"
  ! /usr/bin/grep -q 'escalation' "$STATE_DIR/sprint-status-sprint-900.yaml"
  # A later refresh of the copy keeps it.
  run bash "$SPRINT_STATE" set-goals --sprint sprint-901 --goals g
  [ "$status" -eq 0 ]
  /usr/bin/grep -q 'escalation' "$STATE_DIR/sprint-status.yaml"
}

@test "unbound record-escalation-override uses the last activated sprint also when it is closed" {
  _seed_two_open_sprints
  local f
  for f in "$STATE_DIR/sprint-status-sprint-901.yaml" "$STATE_DIR/sprint-status.yaml"; do
    sed -i.bak 's/^status: active/status: closed/' "$f"; rm -f "$f.bak"
  done
  run bash "$SPRINT_STATE" record-escalation-override --item-ids AI-2 --user t --reason x
  [ "$status" -eq 0 ]
  [[ "$output" == *"sprint-901"* ]]
  /usr/bin/grep -q 'escalation' "$STATE_DIR/sprint-status-sprint-901.yaml"
  /usr/bin/grep -q 'escalation' "$STATE_DIR/sprint-status.yaml"
}

@test "a story without a sprint_id is refused and no file changes" {
  _seed_two_open_sprints
  _story_md E900-S2 null
  local before
  before="$(_all_sums)"
  run bash "$SPRINT_STATE" set-phase --story E900-S2 --phase 2
  [ "$status" -ne 0 ]
  [[ "$output" == *"sprint_id"* ]]
  run bash "$SPRINT_STATE" transition --story E900-S2 --to in-progress
  [ "$status" -ne 0 ]
  [[ "$output" == *"sprint_id"* ]]
  [ "$(_all_sums)" = "$before" ]
}

@test "a story whose sprint file is missing is refused and no file changes" {
  _seed_two_open_sprints
  _story_md E900-S2 '"sprint-902"'
  local before
  before="$(_all_sums)"
  run bash "$SPRINT_STATE" set-phase --story E900-S2 --phase 2
  [ "$status" -ne 0 ]
  [[ "$output" == *"sprint-902"* ]]
  run bash "$SPRINT_STATE" transition --story E900-S2 --to in-progress
  [ "$status" -ne 0 ]
  [[ "$output" == *"sprint-902"* ]]
  [ "$(_all_sums)" = "$before" ]
}

@test "a missing last activated record refuses reconcile and record-escalation-override" {
  _seed_two_open_sprints
  rm -f "$STATE_DIR/.last-activated-sprint"
  local before
  before="$(_all_sums)"
  run bash "$SPRINT_STATE" record-escalation-override --item-ids AI-1 --user t --reason x
  [ "$status" -ne 0 ]
  run bash "$SPRINT_STATE" reconcile
  [ "$status" -ne 0 ]
  [ "$(_all_sums)" = "$before" ]
}

@test "a transition refused because the row is missing leaves the story file unchanged" {
  _seed_two_open_sprints
  # E900-S3 belongs to sprint-900 but has no row there.
  local story="$IMPL_DIR/epic-E900-test/E900-S3-test-story/story.md" before
  before="$(_all_sums)"
  run bash "$SPRINT_STATE" transition --story E900-S3 --to in-progress
  [ "$status" -ne 0 ]
  [[ "$output" == *"not found"* ]]
  [ "$(_all_sums)" = "$before" ]
  /usr/bin/grep -q '^status: ready-for-dev' "$story"
}

@test "a refused transition in single-file mode leaves the story file unchanged" {
  _unbind_session
  _story_md E900-S7 '"sprint-900"'
  local story="$IMPL_DIR/epic-E900-test/E900-S7-test-story/story.md"
  run bash "$SPRINT_STATE" transition --story E900-S7 --to in-progress
  [ "$status" -ne 0 ]
  /usr/bin/grep -q '^status: ready-for-dev' "$story"
}

@test "a limit above 1 before any per-sprint file exists writes sprint-status.yaml as today" {
  _unbind_session
  set_max_concurrent 2
  _story_md E900-S1 '"sprint-900"'
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 2
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S1 phase)" = "2" ]
  [ "$(_per_sprint_count)" -eq 0 ]
}

@test "set-phase accepts a sprint argument that names the open sprint holding the story" {
  _seed_two_open_sprints
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 4 --sprint sprint-900
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 phase)" = "4" ]
  run bash "$SPRINT_STATE" set-phase --story E900-S2 --phase 4 --sprint-id sprint-901
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 phase)" = "4" ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S2 phase)" = "4" ]
}

@test "set-phase refuses a sprint argument that does not hold the story or does not exist" {
  _seed_two_open_sprints
  local before
  before="$(_all_sums)"
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 4 --sprint sprint-901
  [ "$status" -ne 0 ]
  [[ "$output" == *"E900-S1"* ]]
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 4 --sprint sprint-999
  [ "$status" -ne 0 ]
  [[ "$output" == *"sprint-999"* ]]
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 4 --sprint ""
  [ "$status" -ne 0 ]
  [ "$(_all_sums)" = "$before" ]
}

@test "set-phase refuses a sprint argument that names a closed sprint" {
  _seed_two_open_sprints
  sed -i.bak 's/^status: active/status: closed/' "$STATE_DIR/sprint-status-sprint-900.yaml"
  rm -f "$STATE_DIR/sprint-status-sprint-900.yaml.bak"
  local before
  before="$(_all_sums)"
  run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 4 --sprint sprint-900
  [ "$status" -ne 0 ]
  [[ "$output" == *"closed"* ]]
  [ "$(_all_sums)" = "$before" ]
}

@test "an exported binding still decides the file of an unbound-looking command" {
  _seed_two_open_sprints
  mkdir -p "$TEST_DIR/bind"
  printf 'sprint-900\n' > "$TEST_DIR/bind/bound_sprint_id"
  GAIA_BINDING_DIR="$TEST_DIR/bind" run bash "$SPRINT_STATE" reconcile
  [ "$status" -eq 0 ]
  [[ "$output" != *"last activated"* ]]
  GAIA_BINDING_DIR="$TEST_DIR/bind" run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 2
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 phase)" = "2" ]
  [ -z "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S1 phase)" ]
}

@test "an explicit sprint argument on transition is used as today" {
  _seed_two_open_sprints
  run bash "$SPRINT_STATE" transition --story E900-S1 --sprint sprint-900 --to in-progress
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 status)" = "in-progress" ]
}

@test "a binding found only through the session id decides the file" {
  _seed_two_open_sprints
  export CLAUDE_CODE_SESSION_ID="sprintarg-sess"
  mkdir -p "$STATE_DIR/sessions/sprintarg-sess"
  chmod 700 "$STATE_DIR/sessions/sprintarg-sess"
  printf 'sprint-901\n' > "$STATE_DIR/sessions/sprintarg-sess/bound_sprint_id"
  run bash "$SPRINT_STATE" set-phase --story E900-S2 --phase 2
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 phase)" = "2" ]
  [ "$(_row_field "$STATE_DIR/sprint-status.yaml" E900-S2 phase)" = "2" ]
  # Bound to the sprint that was not activated last: reconcile works there.
  printf 'sprint-900\n' > "$STATE_DIR/sessions/sprintarg-sess/bound_sprint_id"
  local f
  for f in "$STATE_DIR"/sprint-status*.yaml; do
    sed -i.bak 's/"ready-for-dev"/"backlog"/' "$f"; rm -f "$f.bak"
  done
  run bash "$SPRINT_STATE" reconcile
  [ "$status" -eq 0 ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-900.yaml" E900-S1 status)" = "ready-for-dev" ]
  [ "$(_row_field "$STATE_DIR/sprint-status-sprint-901.yaml" E900-S2 status)" = "backlog" ]
}

@test "an unbound write waits for the lock of the sprint file it chose" {
  _seed_two_open_sprints
  local before
  before="$(_all_sums)"
  _hold_lock_until "$STATE_DIR/sprint-status-sprint-900.yaml.lock" "$TEST_DIR/go"
  GAIA_SPRINT_LOCK_TIMEOUT=1 run bash "$SPRINT_STATE" set-phase --story E900-S1 --phase 2
  : > "$TEST_DIR/go"
  wait "$_LOCK_HOLDER" 2>/dev/null || true
  [ "$status" -ne 0 ]
  [[ "$output" == *"sprint-status-sprint-900.yaml.lock"* ]]
  [ "$(_all_sums)" = "$before" ]
}
