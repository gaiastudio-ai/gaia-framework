#!/usr/bin/env bats
# test-strategy-tool-coverage.bats — the test strategy uses the shipped
# adapters and the configured tools.
#
# Covers:
#   - list-adapters.sh --json: machine-readable registry (built-in + custom)
#   - tool-inventory.sh: configured `tools:` providers plus the adapter
#     registry, grouped by category, for the strategy author to map
#   - finalize.sh: a strategy that configures tools must name every
#     configured provider in its "Tools and adapters" section and say which
#     categories are not covered

load 'test_helper.bash'
bats_require_minimum_version 1.5.0

setup() {
  common_setup
  PLUGIN_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  LIST_ADAPTERS="$PLUGIN_ROOT/scripts/list-adapters.sh"
  INVENTORY="$PLUGIN_ROOT/skills/gaia-test-strategy/scripts/tool-inventory.sh"
  FINALIZE="$PLUGIN_ROOT/skills/gaia-test-strategy/scripts/finalize.sh"
  SKILL_MD="$PLUGIN_ROOT/skills/gaia-test-strategy/SKILL.md"
  PROJ="$BATS_TEST_TMPDIR/proj"
  mkdir -p "$PROJ/.gaia/config" "$PROJ/.gaia/artifacts/planning-artifacts"
  export GAIA_LIST_TOOLS_SKIP_PROBE=1
}

teardown() { common_teardown; }

_config_with_tools() {
  cat > "$PROJ/.gaia/config/project-config.yaml" <<'YAML'
project_name: tool-coverage
test_execution: {}
test_execution_bridge: {}
environments: {}
tools:
  sast:
    provider: semgrep
  secrets:
    provider: gitleaks
  aggregation:
    sarif_merge_enabled: true
YAML
}

_config_without_tools() {
  cat > "$PROJ/.gaia/config/project-config.yaml" <<'YAML'
project_name: tool-coverage
test_execution: {}
test_execution_bridge: {}
environments: {}
YAML
}

_make_custom_adapter() {
  local d="$PROJ/.gaia/custom/adapters/$1"
  mkdir -p "$d"
  cat > "$d/adapter.json" <<JSON
{
  "provider": "$2",
  "category": "$3",
  "runtime-profile": "subprocess",
  "default-timeout-seconds": 30,
  "file-extensions": [],
  "version-range": ">=1.0.0",
  "description": "$1 project adapter"
}
JSON
}

# _strategy <tools-section-body or NONE>
_strategy() {
  local f="$PROJ/.gaia/artifacts/planning-artifacts/test-strategy.md"
  {
    printf -- '---\nartifact_type: test-strategy\n---\n# Test Strategy\n'
    printf '## Risk Assessment\nHigh, medium, low.\n'
    printf '## Test levels\nUnit, integration, e2e (test pyramid).\n'
    printf '## Quality gates\nCoverage target 80%%.\n'
    if [ "$1" != "NONE" ]; then
      printf '## Tools and adapters\n%s\n' "$1"
    fi
    printf '## Appendix\nsemgrep gitleaks mentioned outside the tools section.\n'
  } > "$f"
  printf '%s\n' "$f"
}

_finalize() {
  cd "$PROJ"
  run --separate-stderr env TEST_STRATEGY_ARTIFACT="$1" bash "$FINALIZE"
}

# ── list-adapters.sh --json ───────────────────────────────────────────

@test "list-adapters --json prints one object per adapter with category and provider" {
  run --separate-stderr "$LIST_ADAPTERS" --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e 'type == "array" and length > 30' >/dev/null
  echo "$output" | jq -e 'map(select(.name == "semgrep"))[0]
    | .category == "sast" and .provider == "semgrep" and .source == "built-in"' >/dev/null
}

@test "list-adapters --json marks a project adapter as custom" {
  _make_custom_adapter house-runner house e2e-runner
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
    "$LIST_ADAPTERS" --json
  [ "$status" -eq 0 ]
  echo "$output" | jq -e 'map(select(.name == "house-runner"))[0]
    | .source == "custom" and .category == "e2e-runner"' >/dev/null
}

# ── tool-inventory.sh ─────────────────────────────────────────────────

@test "tool inventory lists each configured provider with its adapter" {
  _config_with_tools
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  echo "$output" | grep -Eq '^\| sast \| semgrep \| semgrep \|'
  echo "$output" | grep -Eq '^\| secrets \| gitleaks \| gitleaks \|'
  # The reserved aggregation key is settings, not a tool category.
  ! echo "$output" | grep -q '^| aggregation |'
}

@test "tool inventory flags a configured provider that has no adapter" {
  _config_with_tools
  printf '  dast:\n    provider: in-house-zap\n' >> "$PROJ/.gaia/config/project-config.yaml"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  echo "$output" | grep -Eq '^\| dast \| in-house-zap \| no adapter \|'
}

@test "tool inventory lists every shipped adapter category, including e2e runners" {
  _config_without_tools
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'No tools are configured'
  local cat
  for cat in sast secret-scan dep-audit dast e2e-runner perf-tool a11y-scanner linter; do
    echo "$output" | grep -Eq "^\| ${cat} \|" || { echo "missing category $cat"; return 1; }
  done
  echo "$output" | grep -q 'playwright-e2e'
  echo "$output" | grep -q 'osv-scanner'
}

@test "tool inventory lists the mutation adapters and other shipped test tools" {
  _config_without_tools
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  echo "$output" | grep -Eq '^\| mutation \| .*mutation-bash.*mutation-go'
  echo "$output" | grep -Eq '^\| other \| .*dead-code.*grype'
  # Release publishing is not part of a test strategy.
  ! echo "$output" | grep -q 'publish-npm'
}

@test "tool inventory includes the project's own adapters" {
  _config_without_tools
  _make_custom_adapter house-runner house e2e-runner
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q 'house-runner (project)'
}

# ── finalize.sh tool coverage checks ──────────────────────────────────

@test "finalize passes when every configured provider is named in the tools section" {
  _config_with_tools
  local f
  f="$(_strategy '| sast | semgrep | pre-merge gate |
| secrets | gitleaks | pre-merge gate |
Not covered: dast (no deployed environment yet).')"
  _finalize "$f"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"[PASS] SV-07"* ]]
  [[ "$stderr" == *"[PASS] SV-08"* ]]
}

@test "finalize fails when a configured provider is missing from the tools section" {
  _config_with_tools
  local f
  f="$(_strategy '| sast | semgrep | pre-merge gate |
Not covered: dast (no deployed environment yet).')"
  _finalize "$f"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-08"* ]]
  [[ "$stderr" == *"gitleaks"* ]]
}

@test "finalize fails when tools are configured and the tools section is absent" {
  _config_with_tools
  local f
  f="$(_strategy NONE)"
  _finalize "$f"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-07"* ]]
}

@test "finalize fails when the tools section does not say what is not covered" {
  _config_with_tools
  local f
  f="$(_strategy '| sast | semgrep | pre-merge gate |
| secrets | gitleaks | pre-merge gate |')"
  _finalize "$f"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-07"* ]]
}

@test "finalize keeps passing a strategy without a tools section when no tools are configured" {
  _config_without_tools
  local f
  f="$(_strategy NONE)"
  _finalize "$f"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"SV-07"* ]]
}

# ── SKILL.md wiring ───────────────────────────────────────────────────

@test "plan mode loads the tool inventory and asks for a tools and adapters section" {
  grep -q 'tool-inventory.sh' "$SKILL_MD"
  grep -q 'Tools and adapters' "$SKILL_MD"
  grep -q 'SV-07' "$SKILL_MD"
  grep -q 'SV-08' "$SKILL_MD"
}
