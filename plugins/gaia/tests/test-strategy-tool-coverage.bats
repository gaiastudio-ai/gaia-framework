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
  grep -Eq '^\| sast \| semgrep \| semgrep \|' <<<"$output"
  grep -Eq '^\| secrets \| gitleaks \| gitleaks \|' <<<"$output"
  # The reserved aggregation key is settings, not a tool category.
  ! grep -q '^| aggregation |' <<<"$output"
}

@test "tool inventory flags a configured provider that has no adapter" {
  _config_with_tools
  printf '  dast:\n    provider: in-house-zap\n' >> "$PROJ/.gaia/config/project-config.yaml"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -Eq '^\| dast \| in-house-zap \| no adapter \|' <<<"$output"
}

@test "tool inventory lists every shipped adapter category, including e2e runners" {
  _config_without_tools
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -q 'No tools are configured' <<<"$output"
  local cat
  for cat in sast secret-scan dep-audit dast e2e-runner perf-tool a11y-scanner linter; do
    grep -Eq "^\| ${cat} \|" <<<"$output" || { echo "missing category $cat"; return 1; }
  done
  grep -q 'playwright-e2e' <<<"$output"
  grep -q 'osv-scanner' <<<"$output"
}

@test "tool inventory lists the mutation adapters and other shipped test tools" {
  _config_without_tools
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -Eq '^\| mutation \| .*mutation-bash.*mutation-go' <<<"$output"
  grep -Eq '^\| other \| .*dead-code.*grype' <<<"$output"
  # Release publishing is not part of a test strategy.
  ! grep -q 'publish-npm' <<<"$output"
}

@test "tool inventory includes the project's own adapters" {
  _config_without_tools
  _make_custom_adapter house-runner house e2e-runner
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -q 'house-runner (project)' <<<"$output"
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

# ── Strict, fail-closed registry for the inventory ────────────────────

_builtin_copy() {
  # A small built-in root: two valid shipped adapters.
  BUILTIN="$BATS_TEST_TMPDIR/builtin"
  mkdir -p "$BUILTIN"
  cp -R "$PLUGIN_ROOT/scripts/adapters/semgrep" "$PLUGIN_ROOT/scripts/adapters/gitleaks" "$BUILTIN/"
}

@test "list-adapters --json fails on a malformed project adapter" {
  mkdir -p "$PROJ/.gaia/custom/adapters/broken"
  printf '{ not json' > "$PROJ/.gaia/custom/adapters/broken/adapter.json"
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
    "$LIST_ADAPTERS" --json
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"broken"* ]]
}

@test "list-adapters --json fails on a malformed shipped adapter" {
  _builtin_copy
  printf '{ not json' > "$BUILTIN/gitleaks/adapter.json"
  run --separate-stderr env BUILTIN_ADAPTERS_DIR="$BUILTIN" \
    CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" "$LIST_ADAPTERS" --json
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"gitleaks"* ]]
}

@test "list-adapters --json fails on adapter metadata that breaks the schema" {
  _make_custom_adapter odd-tool odd not-a-category
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
    "$LIST_ADAPTERS" --json
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"odd-tool"* ]]
  mkdir -p "$PROJ/.gaia/custom/adapters2/no-provider"
  printf '{"category":"sast","runtime-profile":"subprocess","default-timeout-seconds":1,
    "file-extensions":[],"version-range":">=1","description":"x"}' \
    > "$PROJ/.gaia/custom/adapters2/no-provider/adapter.json"
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters2" \
    "$LIST_ADAPTERS" --json
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"no-provider"* ]]
}

@test "list-adapters --json fails when the shipped adapter root is missing" {
  run --separate-stderr env BUILTIN_ADAPTERS_DIR="$BATS_TEST_TMPDIR/nowhere" \
    "$LIST_ADAPTERS" --json
  [ "$status" -eq 1 ]
}

@test "list-adapters --json fails on a project adapter root it cannot read" {
  [ "$(id -u)" -ne 0 ] || skip "root can read any directory"
  mkdir -p "$PROJ/.gaia/custom/adapters"
  chmod 000 "$PROJ/.gaia/custom/adapters"
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
    "$LIST_ADAPTERS" --json
  chmod 755 "$PROJ/.gaia/custom/adapters"
  [ "$status" -eq 1 ]
}

@test "list-adapters --json accepts an absent project adapter root" {
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/none" \
    "$LIST_ADAPTERS" --json
  [ "$status" -eq 0 ]
}

@test "a malformed project adapter does not hide the shipped adapter of the same name" {
  mkdir -p "$PROJ/.gaia/custom/adapters/semgrep"
  printf '{ not json' > "$PROJ/.gaia/custom/adapters/semgrep/adapter.json"
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
    "$LIST_ADAPTERS"
  [ "$status" -eq 0 ]
  grep -E '^  semgrep ' <<<"$output" | grep -vq 'shadowed'
}

@test "tool inventory fails when the adapter registry is invalid" {
  _config_without_tools
  mkdir -p "$PROJ/.gaia/custom/adapters/broken"
  printf '{ not json' > "$PROJ/.gaia/custom/adapters/broken/adapter.json"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 1 ]
}

# ── Checked reading of tools: ─────────────────────────────────────────

_strategy_semgrep_only() {
  _strategy '| sast | semgrep | pre-merge gate |
Not covered: dast (no deployed environment yet).'
}

@test "a quoted tools key is read as configured tools" {
  cat > "$PROJ/.gaia/config/project-config.yaml" <<'YAML'
project_name: quoted
"tools":
  "sast":
    provider: semgrep
  secrets: {provider: gitleaks}
YAML
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -Eq '^\| secrets \| gitleaks \| gitleaks \|' <<<"$output"
  local f
  f="$(_strategy_semgrep_only)"
  _finalize "$f"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-08"*"gitleaks"* ]]
}

@test "an unparseable project config fails the inventory and the checks" {
  printf 'tools:\n  sast: [unclosed\n' > "$PROJ/.gaia/config/project-config.yaml"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 1 ]
  local f
  f="$(_strategy NONE)"
  _finalize "$f"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-07"* ]]
}

@test "a project config that cannot be read fails the inventory and the checks" {
  [ "$(id -u)" -ne 0 ] || skip "root can read any file"
  _config_with_tools
  chmod 000 "$PROJ/.gaia/config/project-config.yaml"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  local inv_status="$status"
  local f
  f="$(_strategy NONE)"
  _finalize "$f"
  chmod 644 "$PROJ/.gaia/config/project-config.yaml"
  [ "$inv_status" -eq 1 ]
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-08"* ]]
}

@test "a tools category that is not a provider mapping is an error" {
  cat > "$PROJ/.gaia/config/project-config.yaml" <<'YAML'
project_name: malformed
tools:
  sast: semgrep
YAML
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"sast"* ]]
  local f
  f="$(_strategy_semgrep_only)"
  _finalize "$f"
  [ "$status" -eq 1 ]
}

@test "finalize reads the config of PROJECT_ROOT when run from another directory" {
  _config_with_tools
  local f
  f="$(_strategy_semgrep_only)"
  mkdir -p "$BATS_TEST_TMPDIR/elsewhere"
  cd "$BATS_TEST_TMPDIR/elsewhere"
  run --separate-stderr env -u CLAUDE_PROJECT_ROOT PROJECT_ROOT="$PROJ" \
    TEST_STRATEGY_ARTIFACT="$f" bash "$FINALIZE"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"[FAIL] SV-08"*"gitleaks"* ]]
}

@test "list-adapters --json fails on an adapter directory it cannot read" {
  [ "$(id -u)" -ne 0 ] || skip "root can read any directory"
  _make_custom_adapter house-runner house e2e-runner
  mkdir -p "$PROJ/.gaia/custom/adapters/locked"
  printf '{}' > "$PROJ/.gaia/custom/adapters/locked/adapter.json"
  chmod 000 "$PROJ/.gaia/custom/adapters/locked"
  run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
    "$LIST_ADAPTERS" --json
  chmod 755 "$PROJ/.gaia/custom/adapters/locked"
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"locked"* ]]
}

@test "list-adapters --json fails on adapter values that break the schema" {
  local bad
  for bad in '."default-timeout-seconds" = -5' '."default-timeout-seconds" = "30"' \
             '."version-range" = 5' '.description = ""' '."file-extensions" = [1]' \
             '.scope = "galaxy"' '."runtime-profile" = "cloud"'; do
    rm -rf "$PROJ/.gaia/custom/adapters"
    _make_custom_adapter odd-tool odd sast
    jq "$bad" "$PROJ/.gaia/custom/adapters/odd-tool/adapter.json" > "$BATS_TEST_TMPDIR/a.json"
    mv "$BATS_TEST_TMPDIR/a.json" "$PROJ/.gaia/custom/adapters/odd-tool/adapter.json"
    run --separate-stderr env CUSTOM_ADAPTERS_DIR="$PROJ/.gaia/custom/adapters" \
      "$LIST_ADAPTERS" --json
    [ "$status" -eq 1 ] || { echo "accepted: $bad"; return 1; }
    [[ "$stderr" == *"odd-tool"* ]] || { echo "no adapter name for: $bad"; return 1; }
  done
}

@test "list-adapters --json fails when reading an adapter field fails" {
  local real_jq fake="$BATS_TEST_TMPDIR/fakejq"
  real_jq="$(command -v jq)"
  mkdir -p "$fake"
  cat > "$fake/jq" <<JQ
#!/usr/bin/env bash
# Fail only the per-field read of "provider"; pass everything else through.
for a in "\$@"; do
  if [ "\$a" = "provider" ]; then exit 3; fi
done
exec "$real_jq" "\$@"
JQ
  chmod +x "$fake/jq"
  run --separate-stderr env PATH="$fake:$PATH" "$LIST_ADAPTERS" --json
  [ "$status" -eq 1 ]
  [[ "$stderr" == *"cannot read provider"* ]]
}

@test "tools values of the wrong type are errors, not an empty tool list" {
  local body f
  f="$(_strategy NONE)"
  for body in 'tools: false' 'tools: "semgrep"' \
              $'tools:\n  sast:\n    provider: semgrep\n    scheduled: false' \
              $'tools:\n  sast:\n    provider: semgrep\n    placement: 5' \
              $'tools:\n  sast:\n    provider: semgrep\n    placement: sometime' \
              $'tools:\n  sast:\n    provider: semgrep\n    scheduled:\n      - provider: sonarqube\n        placement: false'; do
    printf 'project_name: wrong-type\n%s\n' "$body" > "$PROJ/.gaia/config/project-config.yaml"
    run --separate-stderr "$INVENTORY" --project-root "$PROJ"
    [ "$status" -eq 1 ] || { echo "inventory accepted: $body"; return 1; }
    _finalize "$f"
    [ "$status" -eq 1 ] || { echo "finalize accepted: $body"; return 1; }
    [[ "$stderr" == *"[FAIL] SV-08"* ]] || { echo "no SV-08 failure for: $body"; return 1; }
  done
}

@test "null tools and null scheduled values take the defaults" {
  printf 'project_name: nulls\ntools: null\n' > "$PROJ/.gaia/config/project-config.yaml"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -q 'No tools are configured' <<<"$output"
  printf 'project_name: nulls\ntools:\n  sast:\n    provider: semgrep\n    scheduled: null\n' \
    > "$PROJ/.gaia/config/project-config.yaml"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -Eq '^\| sast \| semgrep \| semgrep \| ci-pre-merge \|' <<<"$output"
}

@test "explicit valid gate and scheduled placements are accepted" {
  cat > "$PROJ/.gaia/config/project-config.yaml" <<'YAML'
project_name: placements
tools:
  sast:
    provider: semgrep
    placement: ci-pre-merge
    scheduled:
      - provider: sonarqube
        placement: deployment
  secrets:
    provider: gitleaks
    placement: local
YAML
  run --separate-stderr "$PLUGIN_ROOT/skills/gaia-test-strategy/scripts/configured-tools.sh" \
    --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -q $'^sast\tsemgrep\tci-pre-merge\tgate$' <<<"$output"
  grep -q $'^sast\tsonarqube\tdeployment\tscheduled$' <<<"$output"
  grep -q $'^secrets\tgitleaks\tlocal\tgate$' <<<"$output"
  run --separate-stderr "$INVENTORY" --project-root "$PROJ"
  [ "$status" -eq 0 ]
  grep -Eq '^\| sast \| semgrep \| [^|]+ \| ci-pre-merge \|$' <<<"$output"
  grep -Eq '^\| sast \| sonarqube \(scheduled\) \| [^|]+ \| deployment \|$' <<<"$output"
  grep -Eq '^\| secrets \| gitleaks \| [^|]+ \| local \|$' <<<"$output"
  local f
  f="$(_strategy '| sast | semgrep | pre-merge gate |
| sast | sonarqube | scheduled on deployment |
| secrets | gitleaks | local hook |
Not covered: dast (no deployed environment yet).')"
  _finalize "$f"
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"[PASS] SV-08"* ]]
}
