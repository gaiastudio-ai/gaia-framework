#!/usr/bin/env bash
# dod-check.sh — gaia-dev-story Step 9 Definition of Done helper
#
# Purpose:
#   Run a deterministic, dumb sequence of DoD checks and emit one YAML row
#   per check. Step 9 in SKILL.md parses this output to render a
#   human-readable summary. The script itself contains no LLM reasoning.
#
# Output:
#   YAML list, one row per check:
#     - { item: <name>, status: PASSED|FAILED|SKIPPED, output: <captured stdout/stderr> }
#
# Checks (in order):
#   1. build    — runs `build` if available; PASSED if exit 0, otherwise FAILED.
#   2. tests    — resolves a project-level test command and runs it. The
#                 deterministic precedence is:
#                   (a) bridge tier-1 runner — when the Test Execution Bridge
#                       is enabled in project-config.yaml and a
#                       test-environment manifest carries a tier-1 runner.
#                       The manifest is resolved canonical-first:
#                       .gaia/config/test-environment.yaml, then the legacy
#                       .gaia/artifacts/test-artifacts/test-environment.yaml,
#                       then bare test-environment.yaml in the current
#                       directory (kept for old fixture layouts).
#                   (b) project-config.yaml `test_cmd:` (explicit user choice)
#                   (c) package.json `scripts.test` (via `npm test` if present)
#                   (d) bats discovery — `bats tests/*.bats` if `bats` and
#                       any `tests/*.bats` exist
#                 If none resolve, the row is SKIPPED — never FAILED. When the
#                 bridge is enabled but no manifest was found and no lower tier
#                 resolved either, the SKIPPED reason is "bridge enabled but
#                 no test-environment manifest found"; otherwise it is "no
#                 test runner detected". The system POSIX `/bin/test` binary
#                 is explicitly never used.
#   3. lint     — runs `lint`  if available; PASSED if exit 0, otherwise FAILED.
#   4. secrets  — scans the staged diff and staged file basenames for env-like
#                 files / credentials / canonical secret patterns. Delegates
#                 to dev-story-security-invariants.sh::assert_no_secrets_staged
#                 when available; otherwise inline scan.
#   5. subtasks — counts unchecked subtask boxes in the story file (when
#                 STORY_FILE is provided via env). Always PASSED if STORY_FILE
#                 is unset (no story-file context available).
#   6. pr_merge — always SKIPPED (informational). Output starts with
#                 "not applicable:" when there is no promotion chain, no git
#                 remote, or no git work tree; otherwise "pending:" (the PR is
#                 merged by the later push / PR / CI / merge steps).
#
# Usage:
#   dod-check.sh [--help]
#   Any other argument is a usage error (exit 2) and no check runs.
#
# Environment:
#   STORY_FILE  — optional. Absolute path to the story file for subtask check.
#   PROJECT_PATH — optional. Project root. Defaults to current working dir.
#
# Exit codes:
#   0 — all rows PASSED or SKIPPED
#   1 — at least one row FAILED
#   2 — usage error

set -euo pipefail
LC_ALL=C
export LC_ALL

# Canonical state-tree root.
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-}}}"
SCRIPT_NAME="gaia-dev-story/dod-check.sh"

log()  { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }

usage() {
  cat <<'USAGE'
Usage: dod-check.sh [--help]

Run the Definition of Done checks (build, tests, lint, secrets, subtasks)
for the project in the current directory and emit one YAML row per check.

Options:
  -h, --help   Print this help and exit without running any check.

Environment:
  STORY_FILE    Optional. Absolute path to the story file for the subtask check.
  PROJECT_PATH  Optional. Project root. Defaults to the current directory.

Exit codes:
  0  all rows PASSED or SKIPPED
  1  at least one row FAILED
  2  usage error (unknown option or unexpected argument)
USAGE
}

# Parse arguments before any check runs. The script takes no positional
# arguments, so anything other than --help is a usage error and must stop
# here instead of falling through to a full Definition of Done run.
while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      log "unknown argument: $1"
      usage >&2
      exit 2
      ;;
  esac
done

# Project-root variables that must NOT reach a spawned build / test / lint
# command. This script needs the resolved root for its own config and
# manifest lookups, but the commands it runs are the project's own and must
# see the environment a clean checkout would give them. A caller that exports
# a project root otherwise makes every suite asserting canonical-path
# resolution read that ambient root instead of its own fixture root, turning
# an otherwise clean tree red.
#
# `env -u NAME` is a no-op for an unset NAME and is portable across BSD and
# GNU userland, so no per-variable guard is needed.
_DOD_CLEAN_ENV_VARS="PROJECT_ROOT CLAUDE_PROJECT_ROOT PROJECT_PATH CLAUDE_PLUGIN_ROOT"

# Run a command string with the project-root variables cleared from the
# child environment. Mirrors `bash -c "$cmd"` in every other respect.
_run_clean() {
  local cmd="$1" v
  local prefix="env"
  for v in $_DOD_CLEAN_ENV_VARS; do
    prefix="$prefix -u $v"
  done
  # SC2086: $prefix is a fixed, locally built argv prefix of `env -u NAME`
  # words — word splitting is intended here.
  # shellcheck disable=SC2086
  $prefix bash -c "$cmd"
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_LIB_DIR="$(cd "$SCRIPT_DIR/../../../scripts/lib" 2>/dev/null && pwd || echo "")"
INVARIANTS_LIB="$PLUGIN_LIB_DIR/dev-story-security-invariants.sh"

# Capture stdout+stderr; preserve exit code regardless of pipefail surprises.
_run_check() {
  local out rc
  set +e
  out="$("$@" 2>&1)"
  rc=$?
  set -e
  printf '%s\n%d\n' "$out" "$rc"
}

# Emit one YAML row.
_emit_row() {
  local item="$1" status="$2" out="$3"
  # Single-line `output` — collapse newlines, trim length to 200 chars to
  # keep the YAML compact. The Step 9 parser only needs status; output is
  # diagnostic.
  local one_line
  one_line="$(printf '%s' "$out" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//' | cut -c1-200)"
  # Escape double quotes in output.
  one_line="${one_line//\"/\\\"}"
  printf -- '- { item: %s, status: %s, output: "%s" }\n' "$item" "$status" "$one_line"
}

# Run a named check by trying the project's `<name>` command on PATH.
# If the command is not found (or only resolves to a shell builtin), the
# check is reported as PASSED with a "skipped" output — absence of a tool
# means there is nothing to verify here.
_check_command() {
  local item="$1" cmd="$2"
  local result rc out cmd_path
  # Use `type -P` which ONLY resolves PATH-listed files — bash builtins
  # and aliases are skipped. This matters for the `test` check, since
  # `command -v test` returns the builtin and never the project script.
  cmd_path="$(type -P "$cmd" 2>/dev/null || true)"
  if [ -z "$cmd_path" ] || [ ! -f "$cmd_path" ] || [ ! -x "$cmd_path" ]; then
    # SKIPPED is the canonical "nothing to verify" status.
    # Emitting PASSED here historically masked the absence of a real check.
    _emit_row "$item" "SKIPPED" "no '$cmd' command on PATH"
    return 0
  fi
  # Skip the system POSIX `test` binary (`/bin/test`, `/usr/bin/test`) —
  # running it with no args exits 1 and is never a project test runner.
  # Without this guard `_check_command "tests" "test"` would always FAIL
  # on macOS / Linux dev machines that lack a project-local `test` wrapper.
  # Emit SKIPPED (not PASSED) so the row reflects "no test runner detected"
  # defensively, in case any caller routes the `tests` check through
  # `_check_command` instead of `_check_tests`.
  case "$cmd_path" in
    /bin/test|/usr/bin/test|/usr/local/bin/test)
      _emit_row "$item" "SKIPPED" "'$cmd' resolves to system POSIX builtin ($cmd_path) — no test runner detected"
      return 0
      ;;
  esac
  result="$(_run_check "$cmd_path")"
  rc="$(printf '%s' "$result" | tail -1)"
  out="$(printf '%s' "$result" | sed '$d')"
  if [ "$rc" -eq 0 ]; then
    _emit_row "$item" "PASSED" "$out"
    return 0
  fi
  _emit_row "$item" "FAILED" "$out"
  return 1
}

# --- Test-command resolution -----------------------------------------------
#
# Determine the project test command using a deterministic precedence:
#   0. Test Execution Bridge tier-1 runner — when
#      test_execution_bridge.bridge_enabled: true is set in project-config.yaml
#      AND a test-environment manifest has a tier-1 runner. The manifest is
#      resolved canonical-first: .gaia/config/test-environment.yaml, then
#      the legacy .gaia/artifacts/test-artifacts/test-environment.yaml, then
#      bare test-environment.yaml (kept for old fixture layouts).
#      The bridge tier is rung 0 (when the operator declared the bridge, that
#      IS the project's test runner). Falls through to the lower tiers when the
#      bridge isn't enabled or has no tier-1 runner.
#   1. .gaia/config/project-config.yaml `test_cmd:`   (explicit user choice;
#      legacy config/project-config.yaml is also accepted as fallback)
#   2. package.json `scripts.test`                    (resolved via `npm test`)
#   3. bats discovery on `tests/*.bats`               (if `bats` binary on PATH)
# When nothing resolves, return non-zero — caller emits SKIPPED.
#
# Outputs the resolved command on stdout (single token or quoted argv string)
# in a form that survives `bash -c "$cmd"`.
_resolve_test_cmd() {
  # 0. Test Execution Bridge tier-1 runner.
  # The bridge is rung 0 — when the operator enabled it, the declared runner
  # IS the project's test command. Skip silently when bridge_enabled is false,
  # the manifest is absent, or the manifest carries no tier-1 runner.
  # When the bridge is enabled but no manifest is found, the lower tiers
  # still run; the bridge-specific SKIPPED message appears only when nothing
  # at all resolves.
  local _bridge_no_manifest=0
  local _cfg_bridge=""
  if [ -f "${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/project-config.yaml" ]; then
    _cfg_bridge="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/project-config.yaml"
  elif [ -f "config/project-config.yaml" ]; then
    _cfg_bridge="config/project-config.yaml"
  fi
  if [ -n "$_cfg_bridge" ] && command -v yq >/dev/null 2>&1; then
    local bridge_enabled
    bridge_enabled="$(yq eval '.test_execution_bridge.bridge_enabled // false' "$_cfg_bridge" 2>/dev/null || echo false)"
    if [ "$bridge_enabled" = "true" ]; then
      # Find the manifest. Canonical-first: .gaia/config/, then
      # the legacy .gaia/artifacts/test-artifacts/, then bare
      # test-environment.yaml in the current directory (kept to tolerate
      # old fixture layouts).
      local _manifest=""
      if [ -f "${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/test-environment.yaml" ]; then
        _manifest="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/test-environment.yaml"
      elif [ -f "${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/artifacts/test-artifacts/test-environment.yaml" ]; then
        _manifest="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/artifacts/test-artifacts/test-environment.yaml"
      elif [ -f "test-environment.yaml" ]; then
        _manifest="test-environment.yaml"
      fi
      if [ -n "$_manifest" ]; then
        local bridge_cmd
        bridge_cmd="$(yq eval '[.runners[] | select(.tier == 1)] | .[0].command // ""' "$_manifest" 2>/dev/null || echo "")"
        if [ -n "$bridge_cmd" ] && [ "$bridge_cmd" != "null" ]; then
          printf '%s\n' "$bridge_cmd"
          return 0
        fi
      else
        # Bridge is enabled but no manifest at any path. Remember this and
        # fall through to the lower tiers; exit 2 only if nothing resolves.
        _bridge_no_manifest=1
      fi
    fi
  fi
  # 1. project-config.yaml test_cmd — prefer .gaia/config/,
  # fall back to legacy config/.
  local _cfg=""
  if [ -f "${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/project-config.yaml" ]; then
    _cfg="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/project-config.yaml"
  elif [ -f "config/project-config.yaml" ]; then
    _cfg="config/project-config.yaml"
  fi
  if [ -n "$_cfg" ]; then
    local cmd
    # Match a top-level `test_cmd: <value>` line. Strip surrounding quotes
    # and trailing whitespace; ignore comments after the value.
    cmd="$(awk '
      /^[[:space:]]*test_cmd[[:space:]]*:/ {
        sub(/^[^:]*:[[:space:]]*/, "")
        sub(/[[:space:]]+#.*$/, "")
        sub(/[[:space:]]+$/, "")
        n = length($0)
        if (n >= 2 && substr($0, 1, 1) == "\"" && substr($0, n, 1) == "\"") {
          print substr($0, 2, n - 2); exit
        }
        if (n >= 2 && substr($0, 1, 1) == "'"'"'" && substr($0, n, 1) == "'"'"'") {
          print substr($0, 2, n - 2); exit
        }
        print; exit
      }
    ' "$_cfg")"
    if [ -n "$cmd" ]; then
      printf '%s\n' "$cmd"
      return 0
    fi
    # 1b. Also check the canonical test_execution.tier_1.command.
    # The legacy single `test_cmd:` key is preferred for backward compat,
    # but newer projects may only use the nested form. Use yq when
    # available; fall back to awk.
    if command -v yq >/dev/null 2>&1; then
      cmd="$(yq eval '.test_execution.tier_1.command // ""' "$_cfg" 2>/dev/null || echo "")"
      if [ -n "$cmd" ] && [ "$cmd" != "null" ]; then
        printf '%s\n' "$cmd"
        return 0
      fi
    fi
  fi
  # 1c. pytest fallback. If pytest is on PATH AND there's a tests/ directory
  # with at least one test_*.py file, use pytest. This catches the common
  # pytest+greenfield case where neither test_cmd nor test_execution is
  # hydrated but the operator clearly has a working pytest setup.
  if command -v pytest >/dev/null 2>&1; then
    if find tests -maxdepth 3 -type f -name 'test_*.py' -print -quit 2>/dev/null | grep -q .; then
      printf 'pytest tests/\n'
      return 0
    fi
  fi
  # 2. package.json scripts.test (only if `npm` is on PATH)
  if [ -f "package.json" ] && command -v npm >/dev/null 2>&1; then
    if grep -Eq '"test"[[:space:]]*:' package.json; then
      printf 'npm test\n'
      return 0
    fi
  fi
  # 3. bats discovery on tests/*.bats
  if command -v bats >/dev/null 2>&1; then
    # Use a glob expansion guarded by nullglob so the test for `[ -e $file ]`
    # works even when no match is found.
    local first_match
    first_match="$(find tests -maxdepth 2 -name '*.bats' -print -quit 2>/dev/null || true)"
    if [ -n "$first_match" ]; then
      printf 'bats tests\n'
      return 0
    fi
  fi
  # Nothing resolved. Exit 2 when the bridge was enabled but its manifest was
  # missing, so _check_tests can emit a bridge-specific SKIPPED reason;
  # exit 1 otherwise (generic "no test runner detected").
  if [ "$_bridge_no_manifest" -eq 1 ]; then
    return 2
  fi
  return 1
}

# Run the resolved test command. Emits PASSED / FAILED / SKIPPED YAML row.
_check_tests() {
  local cmd out rc _resolve_rc
  set +e
  cmd="$(_resolve_test_cmd)"
  _resolve_rc=$?
  set -e
  if [ "$_resolve_rc" -eq 2 ]; then
    _emit_row "tests" "SKIPPED" "bridge enabled but no test-environment manifest found"
    return 0
  elif [ "$_resolve_rc" -ne 0 ]; then
    _emit_row "tests" "SKIPPED" "no test runner detected"
    return 0
  fi
  set +e
  # Spawn with the project-root variables cleared (see _run_clean header).
  out="$(_run_clean "$cmd" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    _emit_row "tests" "PASSED" "$out"
    return 0
  fi
  _emit_row "tests" "FAILED" "$out"
  return 1
}

# --- Build / lint command resolution ----------------------------------------
#
# Previously build + lint resolved ONLY via `type -P <name>` (a PATH binary
# literally named "build" / "lint"), while tests used the rich _resolve_test_cmd
# precedence. The split meant a project with `npm run build` + `npm run lint`
# scripts (the overwhelmingly common case) reported build/lint as SKIPPED while
# tests PASSED — an inconsistent, confusing DoD result. _resolve_script_cmd
# brings build + lint to parity with tests:
#   1. .gaia/config/project-config.yaml `<name>_cmd:` (then legacy config/)
#   2. package.json `scripts.<name>` → `npm run <name>`
#   3. a PATH binary literally named <name>
# Returns the resolved command on stdout (exit 0), or non-zero when nothing
# resolves (caller emits SKIPPED).
_resolve_script_cmd() {
  local name="$1"
  # 1. project-config.yaml <name>_cmd
  local _cfg=""
  if [ -f "${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/project-config.yaml" ]; then
    _cfg="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/config/project-config.yaml"
  elif [ -f "config/project-config.yaml" ]; then
    _cfg="config/project-config.yaml"
  fi
  if [ -n "$_cfg" ]; then
    local cmd
    cmd="$(awk -v key="${name}_cmd" '
      $0 ~ "^[[:space:]]*" key "[[:space:]]*:" {
        sub(/^[^:]*:[[:space:]]*/, "")
        sub(/[[:space:]]+#.*$/, "")
        sub(/[[:space:]]+$/, "")
        n = length($0)
        if (n >= 2 && substr($0,1,1) == "\"" && substr($0,n,1) == "\"") { print substr($0,2,n-2); exit }
        if (n >= 2 && substr($0,1,1) == "'"'"'" && substr($0,n,1) == "'"'"'") { print substr($0,2,n-2); exit }
        print; exit
      }
    ' "$_cfg")"
    if [ -n "$cmd" ]; then
      printf '%s\n' "$cmd"
      return 0
    fi
  fi
  # 2. package.json scripts.<name> (only if npm on PATH)
  if [ -f "package.json" ] && command -v npm >/dev/null 2>&1; then
    if grep -Eq "\"${name}\"[[:space:]]*:" package.json; then
      printf 'npm run %s\n' "$name"
      return 0
    fi
  fi
  # 3. a PATH binary literally named <name>
  local cmd_path
  cmd_path="$(type -P "$name" 2>/dev/null || true)"
  if [ -n "$cmd_path" ] && [ -x "$cmd_path" ]; then
    printf '%s\n' "$cmd_path"
    return 0
  fi
  return 1
}

# _check_script <item> <name> — run the resolved build/lint command, emit a row.
# Mirrors _check_tests so build / lint / tests now share one resolution model.
_check_script() {
  local item="$1" name="$2" cmd out rc
  if ! cmd="$(_resolve_script_cmd "$name")"; then
    _emit_row "$item" "SKIPPED" "no '$name' command (project-config ${name}_cmd, package.json scripts.${name}, or PATH binary)"
    return 0
  fi
  set +e
  # Spawn with the project-root variables cleared (see _run_clean header).
  out="$(_run_clean "$cmd" 2>&1)"
  rc=$?
  set -e
  if [ "$rc" -eq 0 ]; then
    _emit_row "$item" "PASSED" "$out"
    return 0
  fi
  _emit_row "$item" "FAILED" "$out"
  return 1
}

# Inline secrets scan fallback (when the lib is not available).
_inline_secrets_scan() {
  local files diff base pat patterns
  files="$(git diff --cached --name-only 2>/dev/null || true)"
  if [ -n "$files" ]; then
    while IFS= read -r f; do
      [ -z "$f" ] && continue
      base="$(basename "$f")"
      if printf '%s' "$base" | grep -Eq '^\.env(\..+)?$'; then
        echo "secrets: staged env-like file: $f"
        return 1
      fi
      if printf '%s' "$base" | grep -qiE 'credentials'; then
        echo "secrets: staged credentials-like file: $f"
        return 1
      fi
    done <<<"$files"
  fi
  diff="$(git diff --cached 2>/dev/null || true)"
  if [ -n "$diff" ]; then
    patterns=(
      'AKIA[0-9A-Z]{16}'
      'gh[ps]_[A-Za-z0-9]{36,}'
      'Bearer[[:space:]]+[A-Za-z0-9._-]+'
      'xox[baprs]-[A-Za-z0-9-]{10,}'
    )
    for pat in "${patterns[@]}"; do
      if printf '%s' "$diff" | grep -Eq "$pat"; then
        echo "secrets: staged content matches pattern: $pat"
        return 1
      fi
    done
  fi
  return 0
}

_check_secrets() {
  local out rc
  if [ -f "$INVARIANTS_LIB" ]; then
    # shellcheck disable=SC1090
    set +e
    out="$(bash -c "source '$INVARIANTS_LIB' && assert_no_secrets_staged" 2>&1)"
    rc=$?
    set -e
  else
    set +e
    out="$(_inline_secrets_scan 2>&1)"
    rc=$?
    set -e
  fi
  if [ "$rc" -eq 0 ]; then
    _emit_row "secrets" "PASSED" "no secrets in staged diff"
    return 0
  fi
  _emit_row "secrets" "FAILED" "$out"
  return 1
}

_check_subtasks() {
  if [ -z "${STORY_FILE:-}" ] || [ ! -f "${STORY_FILE:-/dev/null}" ]; then
    _emit_row "subtasks" "PASSED" "skipped: STORY_FILE unset"
    return 0
  fi
  # Only count `- [ ]` items inside the `## Tasks / Subtasks` section.
  # Unchecked items in `## Definition of Done` (e.g., "PR merged to staging"
  # pre-merge) and `## Acceptance Criteria` are intentionally excluded —
  # they are not subtasks and reflect intentional pre-merge state.
  #
  # Heading match is anchored: literal `## ` prefix + the words
  # "tasks / subtasks" with arbitrary case and tolerant of trailing
  # whitespace. Lowercase-normalize the line, strip trailing whitespace,
  # then compare for exact equality with `## tasks / subtasks`. Any other
  # `^## ` line closes the section. Avoids the legacy fuzzy / case-
  # sensitive `==` comparison that silently dropped sections like
  # `## tasks / subtasks` or `## Tasks / Subtasks   ` (story scenario 4).
  local unchecked
  unchecked="$(awk '
    BEGIN { in_section = 0; count = 0 }
    {
      line = $0
      sub(/[[:space:]]+$/, "", line)
      lower = tolower(line)
      if (lower == "## tasks / subtasks") { in_section = 1; next }
      if (in_section && line ~ /^## /) { in_section = 0 }
      if (in_section && line ~ /^[[:space:]]*-[[:space:]]+\[ \]/) count++
    }
    END { print count }
  ' "$STORY_FILE")"
  if [ "$unchecked" -gt 0 ]; then
    _emit_row "subtasks" "FAILED" "unchecked subtask count: $unchecked"
    return 1
  fi
  _emit_row "subtasks" "PASSED" "all subtasks checked"
  return 0
}

# _check_pr_merge — say whether the "PR merged" Definition of Done item can
# apply to this project. It needs both a configured promotion chain and a git
# remote to push to; without either there is no PR to merge, so the item is
# not applicable and the story's DoD marks it N/A instead of leaving an item
# that can never be met. When it does apply, the merge happens after this
# check (push / PR / CI / merge steps), so the row is pending, never FAILED.
# Always SKIPPED: this row informs, it never blocks.
_check_pr_merge() {
  local code_dir="${PROJECT_PATH:-$PWD}" guard_out="" branch remotes
  if ! git -C "$code_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    _emit_row "pr_merge" "SKIPPED" "not applicable: not a git work tree"
    return 0
  fi
  if [ -x "$SCRIPT_DIR/promotion-chain-guard.sh" ]; then
    guard_out="$("$SCRIPT_DIR/promotion-chain-guard.sh" 2>/dev/null || true)"
  fi
  case "$guard_out" in
    PRESENT:*) branch="${guard_out#PRESENT:}" ;;
    *)
      _emit_row "pr_merge" "SKIPPED" "not applicable: no promotion chain configured"
      return 0
      ;;
  esac
  remotes="$(git -C "$code_dir" remote 2>/dev/null || true)"
  if [ -z "$remotes" ]; then
    _emit_row "pr_merge" "SKIPPED" "not applicable: no git remote"
    return 0
  fi
  _emit_row "pr_merge" "SKIPPED" "pending: PR to $branch is merged after the push, PR and CI steps"
  return 0
}

# ---------- Main ----------
overall=0
# build + lint use _check_script (same config → package.json scripts → PATH
# precedence as tests) instead of the PATH-binary-only _check_command, so
# `npm run build` / `npm run lint` projects no longer get a spurious SKIPPED
# while tests PASS.
_check_script "build" "build" || overall=1
_check_tests                  || overall=1
_check_script "lint"  "lint"  || overall=1
_check_secrets                 || overall=1
_check_subtasks                || overall=1
_check_pr_merge

exit "$overall"
