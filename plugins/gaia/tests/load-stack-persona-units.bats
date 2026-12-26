#!/usr/bin/env bats
# load-stack-persona-units.bats — unit coverage for load-stack-persona.sh helpers
#
# Public-function direct unit tests for load-stack-persona.sh:
#   - canonical_to_filename
#   - detect_stack_from_files
#
# Helpers are sourced via awk-extracted bodies so the script's CLI parsing
# and main pipeline does not execute. Behavioural coverage lives in
# load-stack-persona.bats.

load 'test_helper.bash'

bats_require_minimum_version 1.5.0

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/load-stack-persona.sh"
  # Without the script every test here fails; none may skip or pass by accident.
  if [ ! -f "$SCRIPT" ] || [ ! -x "$SCRIPT" ]; then
    echo "script under test missing or not executable: $SCRIPT" >&2
    return 1
  fi
}
teardown() { common_teardown; }

_load_helpers() {
  local tmp
  tmp="$(mktemp -t persona-helpers.XXXXXX)"
  awk '
    /^canonical_to_filename\(\) \{/,/^\}/ { print; next }
    /^detect_stack_from_files\(\) \{/,/^\}/ { print; next }
  ' "$SCRIPT" > "$tmp"
  # shellcheck disable=SC1090
  source "$tmp"
  rm -f "$tmp"
}

@test "load-stack-persona.sh helpers: the script under test exists and is executable" {
  [ -f "$SCRIPT" ]
  [ -x "$SCRIPT" ]
}

# ---------------------------------------------------------------------------
# canonical_to_filename
# ---------------------------------------------------------------------------

@test "canonical_to_filename: ts-dev -> typescript-dev.md" {
  _load_helpers
  got="$(canonical_to_filename ts-dev)"
  [ "$got" = "typescript-dev.md" ]
}

@test "canonical_to_filename: java-dev -> java-dev.md" {
  _load_helpers
  got="$(canonical_to_filename java-dev)"
  [ "$got" = "java-dev.md" ]
}

@test "canonical_to_filename: python-dev -> python-dev.md" {
  _load_helpers
  got="$(canonical_to_filename python-dev)"
  [ "$got" = "python-dev.md" ]
}

@test "canonical_to_filename: go-dev -> go-dev.md" {
  _load_helpers
  got="$(canonical_to_filename go-dev)"
  [ "$got" = "go-dev.md" ]
}

@test "canonical_to_filename: flutter-dev -> flutter-dev.md" {
  _load_helpers
  got="$(canonical_to_filename flutter-dev)"
  [ "$got" = "flutter-dev.md" ]
}

@test "canonical_to_filename: mobile-dev -> mobile-dev.md" {
  _load_helpers
  got="$(canonical_to_filename mobile-dev)"
  [ "$got" = "mobile-dev.md" ]
}

@test "canonical_to_filename: angular-dev -> angular-dev.md" {
  _load_helpers
  got="$(canonical_to_filename angular-dev)"
  [ "$got" = "angular-dev.md" ]
}

@test "canonical_to_filename: unknown stack returns non-zero" {
  _load_helpers
  run canonical_to_filename "no-such-stack"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# detect_stack_from_files
# ---------------------------------------------------------------------------

@test "detect_stack_from_files: angular.json -> angular-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-ng"; mkdir -p "$root"
  : > "$root/angular.json"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "angular-dev" ]
}

@test "detect_stack_from_files: pubspec.yaml -> flutter-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-flutter"; mkdir -p "$root"
  : > "$root/pubspec.yaml"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "flutter-dev" ]
}

@test "detect_stack_from_files: go.mod -> go-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-go"; mkdir -p "$root"
  : > "$root/go.mod"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "go-dev" ]
}

@test "detect_stack_from_files: pom.xml -> java-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-java"; mkdir -p "$root"
  : > "$root/pom.xml"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "java-dev" ]
}

@test "detect_stack_from_files: requirements.txt -> python-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-py"; mkdir -p "$root"
  : > "$root/requirements.txt"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "python-dev" ]
}

@test "detect_stack_from_files: tsconfig.json -> ts-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-ts"; mkdir -p "$root"
  echo '{}' > "$root/tsconfig.json"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "ts-dev" ]
}

@test "detect_stack_from_files: AndroidManifest.xml under app/src/main -> mobile-dev" {
  _load_helpers
  local root="$TEST_TMP/proj-android"; mkdir -p "$root/app/src/main"
  : > "$root/app/src/main/AndroidManifest.xml"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "mobile-dev" ]
}

@test "detect_stack_from_files: angular.json takes precedence over package.json" {
  _load_helpers
  local root="$TEST_TMP/proj-mixed"; mkdir -p "$root"
  : > "$root/angular.json"
  echo '{}' > "$root/package.json"
  got="$(detect_stack_from_files "$root")"
  [ "$got" = "angular-dev" ]
}

@test "detect_stack_from_files: empty project returns non-zero" {
  _load_helpers
  local root="$TEST_TMP/proj-empty"; mkdir -p "$root"
  run detect_stack_from_files "$root"
  [ "$status" -ne 0 ]
}

# ---------------------------------------------------------------------------
# Declared-stack helpers
# ---------------------------------------------------------------------------

_load_declared_helpers() {
  local tmp
  tmp="$(mktemp -t persona-helpers.XXXXXX)"
  awk '
    /^detect_stack_from_files\(\) \{/,/^\}/ { print; next }
    /^language_to_canonical\(\) \{/,/^\}/ { print; next }
    /^find_project_config\(\) \{/,/^\}/ { print; next }
    /^declared_stack_languages\(\) \{/,/^\}/ { print; next }
    /^config_problem\(\) \{/,/^\}/ { print; next }
    /^resolve_declared_stack\(\) \{/,/^\}/ { print; next }
  ' "$SCRIPT" > "$tmp"
  # shellcheck disable=SC1090
  source "$tmp"
  rm -f "$tmp"
}

_cfg_with_languages() {
  local root="$1"; shift
  mkdir -p "$root/.gaia/config"
  {
    printf 'stacks:\n'
    local l; for l in "$@"; do
      printf '  - name: s-%s\n    language: %s\n    paths: ["src/**"]\n' "$l" "$l"
    done
    printf 'platforms: []\n'
  } > "$root/.gaia/config/project-config.yaml"
}

@test "language_to_canonical: typescript -> ts-dev, bash -> bash-dev, canonical passthrough" {
  _load_declared_helpers
  [ "$(language_to_canonical typescript)" = "ts-dev" ]
  [ "$(language_to_canonical TypeScript)" = "ts-dev" ]
  [ "$(language_to_canonical bash)" = "bash-dev" ]
  [ "$(language_to_canonical golang)" = "go-dev" ]
  [ "$(language_to_canonical java-dev)" = "java-dev" ]
}

@test "language_to_canonical: java-maven, java-gradle, c and cpp" {
  _load_declared_helpers
  [ "$(language_to_canonical java-maven)" = "java-dev" ]
  [ "$(language_to_canonical java-gradle)" = "java-dev" ]
  [ "$(language_to_canonical c)" = "embedded-dev" ]
  [ "$(language_to_canonical cpp)" = "embedded-dev" ]
}

@test "language_to_canonical: unknown language returns non-zero" {
  _load_declared_helpers
  run language_to_canonical cobol
  [ "$status" -ne 0 ]
  [ -z "$output" ]
}

@test "find_project_config: finds .gaia/config/project-config.yaml, fails when absent" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-cfg"
  _cfg_with_languages "$root" python
  unset GAIA_SHARED_CONFIG
  [ "$(find_project_config "$root")" = "$root/.gaia/config/project-config.yaml" ]
  run find_project_config "$TEST_TMP/nowhere"
  [ "$status" -ne 0 ]
}

@test "declared_stack_languages: lists languages in declaration order" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-langs"
  _cfg_with_languages "$root" typescript python
  got="$(declared_stack_languages "$root/.gaia/config/project-config.yaml" | tr '\n' ' ')"
  [ "$got" = "typescript python " ]
}

@test "declared_stack_languages: an entry without a language prints a dash" {
  _load_declared_helpers
  local cfg="$TEST_TMP/no-lang.yaml"
  cat > "$cfg" <<'YAML'
stacks:
  - name: web
    language: typescript
    paths:
      - "src/**"
  - name: infra
    paths: ["ops/**"]
  - name: blank
    language:
platforms: []
YAML
  local want got
  want="$(printf 'typescript\n-\n-')"
  got="$(declared_stack_languages "$cfg")"
  [ "$got" = "$want" ]
  # The awk reader (no usable yq) gives the same list.
  yq() { return 1; }
  got="$(declared_stack_languages "$cfg")"
  [ "$got" = "$want" ]
}

@test "resolve_declared_stack: a matching marker does not make several different stacks an answer" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-multi"
  _cfg_with_languages "$root" typescript python
  : > "$root/requirements.txt"
  run resolve_declared_stack "$root"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

@test "resolve_declared_stack: a marker outside the declared set does not yield the first declared" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-first"
  _cfg_with_languages "$root" typescript python
  : > "$root/go.mod"
  run resolve_declared_stack "$root"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

@test "resolve_declared_stack: a supported language next to an unsupported one gives no answer" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-unsup"
  _cfg_with_languages "$root" typescript rust
  run resolve_declared_stack "$root"
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

@test "resolve_declared_stack: only unsupported languages count as nothing declared" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-only-unsup"
  _cfg_with_languages "$root" rust cobol
  run --separate-stderr resolve_declared_stack "$root"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  [[ "$stderr" == *"'rust', 'cobol'"* ]] || { echo "note does not name them: $stderr"; return 1; }
}

@test "resolve_declared_stack: several declared stacks with one persona give that persona" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-same"
  _cfg_with_languages "$root" typescript javascript
  : > "$root/go.mod"
  [ "$(resolve_declared_stack "$root")" = "ts-dev" ]
}

@test "config_problem: silent for a good config, names the problem otherwise" {
  _load_declared_helpers
  declare -F config_problem >/dev/null || { echo "config_problem is not defined"; return 1; }
  local root="$TEST_TMP/proj-problem" cfg
  _cfg_with_languages "$root" typescript
  cfg="$root/.gaia/config/project-config.yaml"
  [ -z "$(config_problem "$cfg")" ]
  # A yq that fails on everything is unusable; it does not make the file bad.
  yq() { return 1; }
  [ -z "$(config_problem "$cfg")" ]
  # A yq that works but rejects this file does.
  yq() { local last; for last in "$@"; do :; done; [ "$last" = "-" ] && echo 1; }
  [ "$(config_problem "$cfg")" = "is not valid YAML" ]
}

@test "resolve_declared_stack: no config returns non-zero" {
  _load_declared_helpers
  local root="$TEST_TMP/proj-nocfg"; mkdir -p "$root"
  run resolve_declared_stack "$root"
  [ "$status" -ne 0 ]
}
