#!/usr/bin/env bats
# run-stack-tests.bats — TDD tests for run-stack-tests.sh
#
# Public functions covered (per the public-function coverage gate): parse_args, resolve_test_command,
# resolve_language_for_stack, main.

load 'test_helper.bash'

setup() {
  common_setup

  SCRIPT="$SCRIPTS_DIR/run-stack-tests.sh"

  # Minimal project config with two stacks of different languages.
  cat > "$TEST_TMP/project-config.yaml" <<'YAML'
stacks:
  - name: api
    language: typescript
    path: src/api
  - name: gaia-plugin
    language: bash
    paths:
      - "plugins/gaia/scripts/**"
      - "plugins/gaia/tests/**"
  - name: worker
    language: python
    path: src/worker
  - name: mobile
    language: kotlin
    path: src/mobile
YAML

  # Config with a per-stack test_cmd field (future-proof).
  cat > "$TEST_TMP/config-with-test-cmd.yaml" <<'YAML'
stacks:
  - name: custom-stack
    language: bash
    path: src/custom
    test_cmd: "make test-custom"
  - name: api
    language: typescript
    path: src/api
YAML
}

teardown() { common_teardown; }

# =========================================================================
# Public-function coverage gate: source the script and verify every public function resolves
# =========================================================================

@test "source script — parse_args is callable" {
  source "$SCRIPT"
  type parse_args
}

@test "source script — resolve_test_command is callable" {
  source "$SCRIPT"
  type resolve_test_command
}

@test "source script — resolve_language_for_stack is callable" {
  source "$SCRIPT"
  type resolve_language_for_stack
}

@test "source script — main is callable" {
  source "$SCRIPT"
  type main
}

@test "sourcing the script does not run main" {
  run bash -c 'source "'"$SCRIPT"'" && echo "sourced-ok"'
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"sourced-ok"* ]]
  # Should NOT contain test execution output or error messages
  [[ "$output" != *'HALT'* ]]
  [[ "$output" != *'unknown stack'* ]]
}

# =========================================================================
# Stack-to-command resolution: bash language falls back to bats suite
# =========================================================================

@test "bash stack resolves to bats test command" {
  source "$SCRIPT"
  local cmd
  cmd="$(resolve_test_command "gaia-plugin" "$TEST_TMP/project-config.yaml")"
  [[ "$cmd" == *"bats"* ]]
}

# =========================================================================
# Stack-to-command resolution: typescript falls back to npm test
# =========================================================================

@test "typescript stack resolves to npm test command" {
  source "$SCRIPT"
  local cmd
  cmd="$(resolve_test_command "api" "$TEST_TMP/project-config.yaml")"
  [[ "$cmd" == *"npm"* ]] || [[ "$cmd" == *"npx"* ]]
}

# =========================================================================
# Stack-to-command resolution: python falls back to pytest
# =========================================================================

@test "python stack resolves to pytest command" {
  source "$SCRIPT"
  local cmd
  cmd="$(resolve_test_command "worker" "$TEST_TMP/project-config.yaml")"
  [[ "$cmd" == *"pytest"* ]] || [[ "$cmd" == *"python"* ]]
}

# =========================================================================
# Per-stack test_cmd field takes precedence over language default
# =========================================================================

@test "per-stack test_cmd field overrides language default" {
  source "$SCRIPT"
  local cmd
  cmd="$(resolve_test_command "custom-stack" "$TEST_TMP/config-with-test-cmd.yaml")"
  [[ "$cmd" == "make test-custom" ]]
}

# =========================================================================
# Unknown stack exits non-zero with clear message
# =========================================================================

@test "unknown stack exits non-zero with clear error message" {
  run "$SCRIPT" --config "$TEST_TMP/project-config.yaml" "nonexistent-stack"
  [[ "$status" -ne 0 ]]
  [[ "$output" == *"nonexistent-stack"* ]]
  [[ "$output" == *"not found"* ]] || [[ "$output" == *"unknown"* ]] || [[ "$output" == *"no stack"* ]]
}

# =========================================================================
# Unsupported language exits non-zero with clear message
# =========================================================================

@test "unsupported language exits non-zero with clear message" {
  cat > "$TEST_TMP/legacy.yaml" <<'YAML'
stacks:
  - name: legacy
    language: cobol
    path: src/legacy
YAML
  run "$SCRIPT" --config "$TEST_TMP/legacy.yaml" "legacy"
  [[ "$status" -ne 0 ]]
  [[ "$output" == *"no default test command for language: cobol"* ]]
  [[ "$output" == *"set test_cmd"* ]]
}

# =========================================================================
# Missing stack argument exits non-zero
# =========================================================================

@test "missing stack argument exits non-zero" {
  run "$SCRIPT" --config "$TEST_TMP/project-config.yaml"
  [[ "$status" -ne 0 ]]
}

# =========================================================================
# Language defaults in a user project
# =========================================================================

# _stacks_config: one stack per language, written to $TEST_TMP/stacks.yaml.
_stacks_config() {
  cat > "$TEST_TMP/stacks.yaml" <<'YAML'
stacks:
  - name: cli
    language: bash
    path: .
  - name: android
    language: kotlin
    path: app
  - name: ios
    language: swift
    path: ios
  - name: rn
    language: react-native
    path: mobile
  - name: core
    language: rust
    path: core
  - name: svc
    language: csharp
    path: svc
  - name: svc2
    language: dotnet
    path: svc2
  - name: firmware
    language: embedded
    path: fw
YAML
}

@test "bash default runs the project's tests/ directory, not the framework's own path" {
  _stacks_config
  mkdir -p "$TEST_TMP/proj/tests"
  cd "$TEST_TMP/proj"
  source "$SCRIPT"
  local cmd
  cmd="$(resolve_test_command cli "$TEST_TMP/stacks.yaml")"
  [[ "$cmd" == "bats -r tests" ]]
}

@test "bash default uses test/ when the project has no tests/ directory" {
  _stacks_config
  mkdir -p "$TEST_TMP/proj/test"
  cd "$TEST_TMP/proj"
  source "$SCRIPT"
  local cmd
  cmd="$(resolve_test_command cli "$TEST_TMP/stacks.yaml")"
  [[ "$cmd" == "bats -r test" ]]
}

@test "bash default with no test directory stops with a clear message" {
  _stacks_config
  mkdir -p "$TEST_TMP/proj"
  cd "$TEST_TMP/proj"
  run --separate-stderr "$SCRIPT" --config "$TEST_TMP/stacks.yaml" cli
  [[ "$status" -eq 1 ]]
  [[ "$stderr" == *"no test directory found for stack cli"* ]]
  [[ "$stderr" == *"tests/"* ]]
  [[ "$stderr" == *"set test_cmd"* ]]
  [[ "$stderr" != *"executing:"* ]]
  [[ "$stderr" != *"plugins/gaia"* ]]
}

@test "bash default runs the project's bats files and passes their exit status through" {
  _stacks_config
  mkdir -p "$TEST_TMP/proj/tests/unit"
  cd "$TEST_TMP/proj"
  printf '#!/usr/bin/env bats\n@test "ok" { true; }\n' > tests/unit/pass.bats
  run --separate-stderr "$SCRIPT" --config "$TEST_TMP/stacks.yaml" cli
  [[ "$status" -eq 0 ]]
  [[ "$output" == *"ok 1 ok"* ]]
  printf '#!/usr/bin/env bats\n@test "no" { false; }\n' > tests/unit/fail.bats
  run --separate-stderr "$SCRIPT" --config "$TEST_TMP/stacks.yaml" cli
  [[ "$status" -ne 0 ]]
  [[ "$output" == *"not ok"* ]]
}

@test "kotlin default is gradle test, using the project's wrapper when present" {
  _stacks_config
  mkdir -p "$TEST_TMP/proj"
  cd "$TEST_TMP/proj"
  source "$SCRIPT"
  [[ "$(resolve_test_command android "$TEST_TMP/stacks.yaml")" == "gradle test" ]]
  printf '#!/bin/sh\n' > gradlew
  chmod +x gradlew
  [[ "$(resolve_test_command android "$TEST_TMP/stacks.yaml")" == "./gradlew test" ]]
}

@test "swift, react-native, rust and .NET stacks have defaults" {
  _stacks_config
  cd "$TEST_TMP"
  source "$SCRIPT"
  [[ "$(resolve_test_command ios "$TEST_TMP/stacks.yaml")" == "swift test" ]]
  [[ "$(resolve_test_command rn "$TEST_TMP/stacks.yaml")" == "npm test" ]]
  [[ "$(resolve_test_command core "$TEST_TMP/stacks.yaml")" == "cargo test" ]]
  [[ "$(resolve_test_command svc "$TEST_TMP/stacks.yaml")" == "dotnet test" ]]
  [[ "$(resolve_test_command svc2 "$TEST_TMP/stacks.yaml")" == "dotnet test" ]]
}

@test "embedded stack asks for test_cmd instead of guessing a runner" {
  _stacks_config
  cd "$TEST_TMP"
  run --separate-stderr "$SCRIPT" --config "$TEST_TMP/stacks.yaml" firmware
  [[ "$status" -eq 1 ]]
  [[ "$stderr" == *"no default test command for language: embedded (stack: firmware)"* ]]
  [[ "$stderr" == *"set test_cmd"* ]]
  [[ "$stderr" != *"executing:"* ]]
}
