#!/usr/bin/env bats
# load-stack-persona.bats — unit tests for plugins/gaia/scripts/load-stack-persona.sh (E65-S1)
# Covers TC-DEJ-PERSONA-01..07, EC-4, EC-5.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/load-stack-persona.sh"
  AGENTS_DIR="$(cd "$BATS_TEST_DIRNAME/../agents" && pwd)"
  export AGENTS_DIR
}
teardown() { common_teardown; }

# Each test creates a project root with the canonical stack file under TEST_TMP.

@test "load-stack-persona.sh: --help exits 0" {
  run "$SCRIPT" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"load-stack-persona.sh"* ]]
}

@test "tsconfig.json -> ts-dev resolves to typescript-dev.md (canonical-name -> filename map)" {
  cd "$TEST_TMP"
  echo '{}' > tsconfig.json
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='ts-dev'"* ]] || [[ "$output" == *"stack=ts-dev"* ]]
  [[ "$output" == *"typescript-dev.md"* ]]
}

@test "pom.xml -> java-dev / java-dev.md" {
  cd "$TEST_TMP"
  printf '<project/>\n' > pom.xml
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"java-dev"* ]]
  [[ "$output" == *"java-dev.md"* ]]
}

@test "requirements.txt -> python-dev / python-dev.md" {
  cd "$TEST_TMP"
  : > requirements.txt
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"python-dev"* ]]
  [[ "$output" == *"python-dev.md"* ]]
}

@test "go.mod -> go-dev / go-dev.md" {
  cd "$TEST_TMP"
  : > go.mod
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"go-dev"* ]]
  [[ "$output" == *"go-dev.md"* ]]
}

@test "pubspec.yaml -> flutter-dev / flutter-dev.md" {
  cd "$TEST_TMP"
  : > pubspec.yaml
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"flutter-dev"* ]]
  [[ "$output" == *"flutter-dev.md"* ]]
}

@test "AndroidManifest.xml -> mobile-dev / mobile-dev.md" {
  cd "$TEST_TMP"
  mkdir -p app/src/main
  : > app/src/main/AndroidManifest.xml
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"mobile-dev"* ]]
  [[ "$output" == *"mobile-dev.md"* ]]
}

@test "angular.json -> angular-dev / angular-dev.md" {
  cd "$TEST_TMP"
  : > angular.json
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"angular-dev"* ]]
  [[ "$output" == *"angular-dev.md"* ]]
}

@test "unsupported stack (no canonical files) -> stderr 'unsupported stack' + exit 2" {
  cd "$TEST_TMP"
  # Bare project, no canonical stack files
  run --separate-stderr "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 2 ]
  [[ "$stderr" == *"unsupported stack"* ]]
}

@test "load-stack-persona.sh: angular.json takes precedence over package.json/tsconfig.json" {
  cd "$TEST_TMP"
  echo '{}' > tsconfig.json
  echo '{}' > package.json
  : > angular.json
  run "$SCRIPT" --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"angular-dev"* ]]
}

@test "load-stack-persona.sh: explicit --stack flag short-circuits heuristics" {
  cd "$TEST_TMP"
  : > go.mod
  run "$SCRIPT" --stack ts-dev --project-root "$TEST_TMP" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"ts-dev"* ]]
  [[ "$output" == *"typescript-dev.md"* ]]
}

@test "explicit --stack bash-dev resolves persona (AC2)" {
  run "$SCRIPT" --stack bash-dev --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='bash-dev'"* ]] || [[ "$output" == *"stack=bash-dev"* ]]
  [[ "$output" == *"bash-dev.md"* ]]
}

@test "explicit --stack embedded-dev resolves persona (AC2)" {
  run "$SCRIPT" --stack embedded-dev --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='embedded-dev'"* ]] || [[ "$output" == *"stack=embedded-dev"* ]]
  [[ "$output" == *"embedded-dev.md"* ]]
}

# ---------------------------------------------------------------------------
# The stack declared in project-config.yaml wins over file markers.
# ---------------------------------------------------------------------------

_declared_project() {
  local lang="$1"
  mkdir -p "$TEST_TMP/proj/.gaia/config" "$TEST_TMP/proj/.gaia/artifacts"
  cat > "$TEST_TMP/proj/.gaia/config/project-config.yaml" <<YAML
project_name: demo
stacks:
  - name: api
    language: $lang
    paths:
      - "src/**"
YAML
  printf -- '---\nkey: demo-story\n---\n# story\n' > "$TEST_TMP/proj/.gaia/artifacts/story.md"
}

@test "declared stack typescript resolves ts-dev when no marker file exists" {
  _declared_project typescript
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT "$SCRIPT" --story-file "$TEST_TMP/proj/.gaia/artifacts/story.md" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='ts-dev'"* ]]
  [[ "$output" == *"typescript-dev.md"* ]]
}

@test "declared stack typescript beats a pyproject.toml marker" {
  _declared_project typescript
  : > "$TEST_TMP/proj/pyproject.toml"
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT "$SCRIPT" --story-file "$TEST_TMP/proj/.gaia/artifacts/story.md" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='ts-dev'"* ]]
}

@test "declared stack is read without yq (awk fallback)" {
  _declared_project TypeScript
  : > "$TEST_TMP/proj/go.mod"
  local nobin="$TEST_TMP/no-yq-bin"; mkdir -p "$nobin"
  local t; for t in bash awk tr sed dirname pwd cat grep find env; do
    ln -s "$(command -v "$t")" "$nobin/$t"
  done
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT PATH="$nobin" bash "$SCRIPT" --project-root "$TEST_TMP/proj" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='ts-dev'"* ]]
}

@test "declared typescript with angular.json keeps the angular-dev refinement" {
  _declared_project typescript
  : > "$TEST_TMP/proj/angular.json"
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT "$SCRIPT" --project-root "$TEST_TMP/proj" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='angular-dev'"* ]]
}

@test "story stack frontmatter still wins over the declared stack" {
  _declared_project typescript
  printf -- '---\nkey: demo-story\nstack: python-dev\n---\n' > "$TEST_TMP/proj/.gaia/artifacts/story.md"
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT "$SCRIPT" --story-file "$TEST_TMP/proj/.gaia/artifacts/story.md" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='python-dev'"* ]]
}

@test "unknown declared language falls back to file markers" {
  _declared_project cobol
  : > "$TEST_TMP/proj/go.mod"
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT "$SCRIPT" --project-root "$TEST_TMP/proj" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='go-dev'"* ]]
}
