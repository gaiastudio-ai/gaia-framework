#!/usr/bin/env bats
# load-stack-persona.bats — unit tests for plugins/gaia/scripts/load-stack-persona.sh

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
  AGENTS_DIR="$(cd "$BATS_TEST_DIRNAME/../agents" && pwd)"
  export AGENTS_DIR
}
teardown() { common_teardown; }

@test "load-stack-persona.sh: the script under test exists and is executable" {
  [ -f "$SCRIPT" ]
  [ -x "$SCRIPT" ]
}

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

@test "--stack wins over one declared stack" {
  _declared_project typescript
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT -u GAIA_SHARED_CONFIG "$SCRIPT" --stack go-dev --project-root "$TEST_TMP/proj" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  [ "${lines[0]}" = "stack='go-dev'" ] || { echo "wrong stack: $output"; return 1; }
}

@test "--stack wins over the story stack and one declared stack" {
  _declared_project typescript
  printf -- '---\nkey: demo-story\nstack: python-dev\n---\n' > "$TEST_TMP/proj/.gaia/artifacts/story.md"
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT -u GAIA_SHARED_CONFIG "$SCRIPT" --stack go-dev --story-file "$TEST_TMP/proj/.gaia/artifacts/story.md" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ] || { echo "exit $status: $output"; return 1; }
  [ "${lines[0]}" = "stack='go-dev'" ] || { echo "wrong stack: $output"; return 1; }
}

@test "unknown declared language falls back to file markers" {
  _declared_project cobol
  : > "$TEST_TMP/proj/go.mod"
  run env -u PROJECT_ROOT -u CLAUDE_PROJECT_ROOT "$SCRIPT" --project-root "$TEST_TMP/proj" --agents-dir "$AGENTS_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"stack='go-dev'"* ]]
}

# ---------------------------------------------------------------------------
# Several different declared stacks: the file markers decide, and it is said.
# ---------------------------------------------------------------------------

# The token the parallel scheduler stops on; only the no-marker note has it.
NO_MARKER_TOKEN='reason=several-stacks-no-marker'

# _multi_project <language...> — a project declaring one stack per argument;
# the argument `-` writes a stack entry that has no language.
_multi_project() {
  PROJ="$TEST_TMP/multi"
  mkdir -p "$PROJ/.gaia/config" "$PROJ/.gaia/artifacts"
  {
    printf 'project_name: demo\nstacks:\n'
    local l n=0
    for l in "$@"; do
      n=$((n + 1))
      printf '  - name: s%s\n' "$n"
      [ "$l" = "-" ] || printf '    language: %s\n' "$l"
      printf '    paths:\n      - "src%s/**"\n' "$n"
    done
    printf 'platforms: []\n'
  } > "$PROJ/.gaia/config/project-config.yaml"
  printf -- '---\nkey: demo-story\n---\n# story\n' > "$PROJ/.gaia/artifacts/story.md"
}

# _persona [args...] — run the resolver on $PROJ with stdout/stderr apart.
_persona() {
  run --separate-stderr env -u GAIA_SHARED_CONFIG "$SCRIPT" --project-root "$PROJ" --agents-dir "$AGENTS_DIR" "$@"
}

# _persona_no_yq — the same with a PATH that has no yq.
_persona_no_yq() {
  local nobin="$TEST_TMP/no-yq-bin" t
  mkdir -p "$nobin"
  for t in bash awk tr sed dirname cat grep find env; do
    [ -e "$nobin/$t" ] || ln -s "$(command -v "$t")" "$nobin/$t"
  done
  run --separate-stderr env -u GAIA_SHARED_CONFIG PATH="$nobin" bash "$SCRIPT" --project-root "$PROJ" --agents-dir "$AGENTS_DIR"
}

# _assert_marker_decided <stack> — that persona, three stdout lines, and one
# stderr line that is the note and does not carry the no-marker token.
_assert_marker_decided() {
  [ "$status" -eq 0 ] || { echo "exit $status: $stderr"; return 1; }
  [ "${lines[0]}" = "stack='$1'" ] || { echo "wrong stack: $output"; return 1; }
  [ "${#lines[@]}" -eq 3 ] || { echo "stdout is not the usual three lines: $output"; return 1; }
  [ "${#stderr_lines[@]}" -eq 1 ] || { echo "expected one stderr line: $stderr"; return 1; }
  [[ "$stderr" == *"several different stacks"*"file markers decide"* ]] || { echo "no reason given: $stderr"; return 1; }
  [[ "$stderr" != *"$NO_MARKER_TOKEN"* ]] || { echo "stop token in the marker note: $stderr"; return 1; }
}

# _assert_no_marker — exit 2 with the token note, then the usual message.
_assert_no_marker() {
  [ "$status" -eq 2 ] || { echo "expected exit 2, got $status: $output"; return 1; }
  [ -z "$output" ] || { echo "stdout not empty: $output"; return 1; }
  [ "${#stderr_lines[@]}" -eq 2 ] || { echo "expected two stderr lines: $stderr"; return 1; }
  [[ "${stderr_lines[0]}" == "load-stack-persona.sh: note: $NO_MARKER_TOKEN "* ]] || { echo "no token note: $stderr"; return 1; }
  [ "${stderr_lines[1]}" = "load-stack-persona.sh: unsupported stack: no canonical stack file detected under $PROJ" ] \
    || { echo "usual message changed: $stderr"; return 1; }
}

@test "typescript and python declared: go.mod gives go-dev with one note" {
  _multi_project typescript python
  : > "$PROJ/go.mod"
  _persona
  _assert_marker_decided go-dev
  _persona_no_yq
  _assert_marker_decided go-dev
}

@test "typescript and python declared: requirements.txt gives python-dev with one note" {
  _multi_project typescript python
  : > "$PROJ/requirements.txt"
  _persona
  _assert_marker_decided python-dev
}

@test "typescript and python declared without a marker: exit 2 with the reason" {
  _multi_project typescript python
  _persona
  _assert_no_marker
  _persona_no_yq
  _assert_no_marker
}

@test "typescript next to an unsupported language: the marker decides" {
  _multi_project typescript rust
  _persona
  _assert_no_marker
  : > "$PROJ/go.mod"
  _persona
  _assert_marker_decided go-dev
  _persona_no_yq
  _assert_marker_decided go-dev
}

@test "typescript next to an entry without a language: the marker decides" {
  _multi_project typescript -
  _persona
  _assert_no_marker
  _persona_no_yq
  _assert_no_marker
  : > "$PROJ/go.mod"
  _persona
  _assert_marker_decided go-dev
  _persona_no_yq
  _assert_marker_decided go-dev
}

@test "a stacks list written without indentation is read the same with and without yq" {
  _multi_project typescript python
  printf 'stacks:\n- name: web\n  language: typescript\n- name: api\n  language: python\nplatforms: []\n' \
    > "$PROJ/.gaia/config/project-config.yaml"
  _persona
  _assert_no_marker
  _persona_no_yq
  _assert_no_marker
}

@test "typescript and javascript declared: ts-dev without a note, also with go.mod" {
  _multi_project typescript javascript
  : > "$PROJ/go.mod"
  _persona
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='ts-dev'" ]
  [ -z "$stderr" ]
  _persona_no_yq
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='ts-dev'" ]
  [ -z "$stderr" ]
}

@test "typescript and javascript declared: angular.json still gives angular-dev without a note" {
  _multi_project typescript javascript
  : > "$PROJ/angular.json"
  _persona
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='angular-dev'" ]
  [ -z "$stderr" ]
}

@test "--stack and the story stack are unchanged and silent with several declared stacks" {
  _multi_project typescript python
  : > "$PROJ/go.mod"
  _persona --stack java-dev
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='java-dev'" ]
  [ -z "$stderr" ]
  printf -- '---\nkey: demo-story\nstack: python\n---\n' > "$PROJ/.gaia/artifacts/story.md"
  _persona --story-file "$PROJ/.gaia/artifacts/story.md"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='python-dev'" ]
  [ -z "$stderr" ]
}

# ---------------------------------------------------------------------------
# No declared stack has a language with a persona: file markers, and one note.
# ---------------------------------------------------------------------------

UNSUPPORTED_NOTE='load-stack-persona.sh: note: no declared stack has a language with a developer persona'

# _assert_unsupported_note <reason> <stack|-> — the file-marker result (`-` for
# no marker) and exactly one note, which gives that reason.
_assert_unsupported_note() {
  [ "${stderr_lines[0]}" = "$UNSUPPORTED_NOTE ($1), so only the file markers decide" ] \
    || { echo "wrong note: $stderr"; return 1; }
  [[ "$stderr" != *"$NO_MARKER_TOKEN"* ]] || { echo "stop token in this note: $stderr"; return 1; }
  if [ "$2" = "-" ]; then
    [ "$status" -eq 2 ] || { echo "expected exit 2, got $status: $output"; return 1; }
    [ -z "$output" ] || { echo "stdout not empty: $output"; return 1; }
    [ "${#stderr_lines[@]}" -eq 2 ] || { echo "expected two stderr lines: $stderr"; return 1; }
    [ "${stderr_lines[1]}" = "load-stack-persona.sh: unsupported stack: no canonical stack file detected under $PROJ" ] \
      || { echo "usual message changed: $stderr"; return 1; }
  else
    [ "$status" -eq 0 ] || { echo "exit $status: $stderr"; return 1; }
    [ "${lines[0]}" = "stack='$2'" ] || { echo "wrong stack: $output"; return 1; }
    [ "${#stderr_lines[@]}" -eq 1 ] || { echo "expected one stderr line: $stderr"; return 1; }
  fi
}

# _check_unsupported <reason> — without and with a marker, with and without yq.
_check_unsupported() {
  _persona
  _assert_unsupported_note "$1" -
  _persona_no_yq
  _assert_unsupported_note "$1" -
  : > "$PROJ/go.mod"
  _persona
  _assert_unsupported_note "$1" go-dev
  _persona_no_yq
  _assert_unsupported_note "$1" go-dev
}

@test "only declared language unsupported: file markers decide and the note names it" {
  _multi_project cobol
  _check_unsupported "'cobol'"
}

@test "only stack entry has no language: file markers decide and the note says so" {
  _multi_project -
  _check_unsupported "an entry without a language"
}

@test "several unsupported entries: one note names each reason once" {
  _multi_project rust - cobol rust -
  _check_unsupported "'rust', an entry without a language, 'cobol'"
}

@test "no declared stacks: no note, only the file-marker result" {
  _multi_project
  _persona
  [ "$status" -eq 2 ]
  [ "$stderr" = "load-stack-persona.sh: unsupported stack: no canonical stack file detected under $PROJ" ] || { echo "$stderr"; return 1; }
  : > "$PROJ/go.mod"
  _persona
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='go-dev'" ]
  [ -z "$stderr" ] || { echo "$stderr"; return 1; }
}

@test "an unsupported declared language is silent when --stack or the story names the stack" {
  _multi_project cobol
  _persona --stack java-dev
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='java-dev'" ]
  [ -z "$stderr" ] || { echo "$stderr"; return 1; }
  printf -- '---\nkey: demo-story\nstack: python\n---\n' > "$PROJ/.gaia/artifacts/story.md"
  _persona --story-file "$PROJ/.gaia/artifacts/story.md"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='python-dev'" ]
  [ -z "$stderr" ] || { echo "$stderr"; return 1; }
}

@test "the language names written by project setup resolve without a note" {
  local pair
  for pair in java-maven=java-dev java-gradle=java-dev c=embedded-dev cpp=embedded-dev; do
    _multi_project "${pair%%=*}"
    _persona
    [ "$status" -eq 0 ] || { echo "$pair: exit $status: $stderr"; return 1; }
    [ "${lines[0]}" = "stack='${pair#*=}'" ] || { echo "$pair: $output"; return 1; }
    [ -z "$stderr" ] || { echo "$pair: $stderr"; return 1; }
  done
}

# ---------------------------------------------------------------------------
# A config that cannot be read or parsed: file markers, and one note.
# ---------------------------------------------------------------------------

# _stub_strict_yq — a yq that parses a one-line probe on stdin and rejects every
# file, so the test does not depend on the yq of the host.
_stub_strict_yq() {
  mkdir -p "$TEST_TMP/strict-yq"
  printf '%s\n' '#!/usr/bin/env bash' 'for last in "$@"; do :; done' \
    '[ "$last" = "-" ] && { echo 1; exit 0; }' 'exit 1' > "$TEST_TMP/strict-yq/yq"
  chmod +x "$TEST_TMP/strict-yq/yq"
}

_persona_strict_yq() {
  run --separate-stderr env -u GAIA_SHARED_CONFIG PATH="$TEST_TMP/strict-yq:$PATH" "$SCRIPT" --project-root "$PROJ" --agents-dir "$AGENTS_DIR"
}

# _check_config_note <reason> <runner> — the one note with that reason, without
# a marker (exit 2 as usual) and with one (the marker decides).
_check_config_note() {
  local note="load-stack-persona.sh: note: the project config $1, so only the file markers decide: $PROJ/.gaia/config/project-config.yaml"
  rm -f "$PROJ/go.mod"
  "$2"
  [ "$status" -eq 2 ] || { echo "expected exit 2, got $status: $output"; return 1; }
  [ "${stderr_lines[0]}" = "$note" ] || { echo "wrong note: $stderr"; return 1; }
  [ "${stderr_lines[1]}" = "load-stack-persona.sh: unsupported stack: no canonical stack file detected under $PROJ" ] \
    || { echo "usual message changed: $stderr"; return 1; }
  [ "${#stderr_lines[@]}" -eq 2 ] || { echo "expected two stderr lines: $stderr"; return 1; }
  : > "$PROJ/go.mod"
  "$2"
  [ "$status" -eq 0 ] || { echo "exit $status: $stderr"; return 1; }
  [ "${lines[0]}" = "stack='go-dev'" ] || { echo "wrong stack: $output"; return 1; }
  [ "$stderr" = "$note" ] || { echo "expected only the note: $stderr"; return 1; }
}

@test "unreadable config: file markers decide and one note says so" {
  [ "$(id -u)" -ne 0 ] || skip "root can read every file"
  _multi_project typescript
  chmod 000 "$PROJ/.gaia/config/project-config.yaml"
  _check_config_note "cannot be read" _persona
  _check_config_note "cannot be read" _persona_no_yq
}

@test "malformed config: file markers decide and one note says so" {
  _multi_project typescript
  # The declared stack is still legible, but the file is not valid YAML.
  printf 'platforms: [\n  : bad\n' >> "$PROJ/.gaia/config/project-config.yaml"
  _stub_strict_yq
  _check_config_note "is not valid YAML" _persona_strict_yq
}

@test "stacks list in a form that needs yq: without yq one note says so" {
  _multi_project
  printf 'stacks: [{name: api, language: typescript}]\n' > "$PROJ/.gaia/config/project-config.yaml"
  _check_config_note "has a stacks list that cannot be read without yq" _persona_no_yq
  local empty
  for empty in '[]' '~' 'null' '# none yet'; do
    printf 'stacks: %s\n' "$empty" > "$PROJ/.gaia/config/project-config.yaml"
    _persona_no_yq
    [ "$status" -eq 0 ] || { echo "$empty: exit $status: $stderr"; return 1; }
    [ -z "$stderr" ] || { echo "$empty: $stderr"; return 1; }
  done
}

@test "a config problem is silent when --stack names the stack" {
  _multi_project
  printf 'stacks: [\n' > "$PROJ/.gaia/config/project-config.yaml"
  _persona --stack java-dev
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "stack='java-dev'" ]
  [ -z "$stderr" ] || { echo "$stderr"; return 1; }
}
