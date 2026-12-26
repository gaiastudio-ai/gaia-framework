#!/usr/bin/env bats
# Second batch of Class-1 script-side canonical-first migration checks.
# Covers additional executable bare-legacy hits found in the final audit.

load 'test_helper.bash'

setup() {
  common_setup
  PLUGIN_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
}

teardown() { common_teardown; }

@test "phase2-execute.sh EVIDENCE_DIR canonical-first" {
  grep -qF '.gaia/artifacts/test-artifacts/test-results' "$PLUGIN_ROOT/skills/gaia-test-automate/scripts/phase2-execute.sh"
}

@test "phase2-execute.sh has no flat-file story glob" {
  local script="$PLUGIN_ROOT/skills/gaia-test-automate/scripts/phase2-execute.sh"
  [ -f "$script" ]
  run grep -qF 'STORY_GLOB' "$script"
  [ "$status" -eq 1 ]
  run grep -qF 'implementation-artifacts/${STORY_KEY}-' "$script"
  [ "$status" -eq 1 ]
}

@test "infer-parent-epic.sh EPICS_FILE canonical-first" {
  grep -qF '.gaia/artifacts/planning-artifacts/epics-and-stories.md' "$PLUGIN_ROOT/skills/gaia-add-feature/scripts/lib/infer-parent-epic.sh"
}

@test "skill-proposal.sh tech-debt-dashboard canonical-first" {
  grep -qF '.gaia/artifacts/implementation-artifacts/tech-debt-dashboard.md' "$PLUGIN_ROOT/skills/gaia-retro/scripts/skill-proposal.sh"
}

@test "load-spec.sh SPEC_PATH canonical-first" {
  grep -qF '.gaia/artifacts/implementation-artifacts/quick-spec-' "$PLUGIN_ROOT/skills/gaia-quick-dev/scripts/load-spec.sh"
}

@test "validate-canonical-filename.sh resolve_impl_dir recognizes canonical .gaia/" {
  grep -qE '\*/\.gaia/artifacts/implementation-artifacts\)' "$PLUGIN_ROOT/skills/gaia-create-story/scripts/validate-canonical-filename.sh"
}
