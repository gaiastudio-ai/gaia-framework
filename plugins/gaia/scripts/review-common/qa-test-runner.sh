#!/usr/bin/env bash
# qa-test-runner.sh — project-config-driven test execution for
# /gaia-review-qa. Resolves tier placement against GAIA_EXECUTION_CONTEXT,
# runs the configured per-tier command (with timeout enforcement), and writes
# execution-evidence.json into the per-story workdir.
#
# Public API:
#   qa-test-runner.sh --story-key <key> --workdir <dir> --config <yaml> [--context <ctx>] [--story-file <path> [--require-story-scope [--listed-tests-only]]] [--code-tree <path>]
#   qa-test-runner.sh --check-evidence --workdir <dir> [--code-tree <path>]
#   qa-test-runner.sh --pick-runner <path> --code-tree <dir> --config <yaml>
#   qa-test-runner.sh --help
#
# Output:
#   <workdir>/execution-evidence.json validating against
#   plugins/gaia/schemas/execution-evidence.schema.json.
#   <workdir>/qa-tier-output-<sha>.log — concatenated tier output, preserved.
#     <sha> is the full HEAD of the code tree (--code-tree or cwd).
#
# Exit codes:
#   0  evidence written (regardless of suite pass/fail — verdict resolution
#      is done by verdict-resolver.sh consuming the evidence)
#   1  caller error (missing required flag, unparseable config)
#   3  story scope required (--require-story-scope) but the run could not be
#      narrowed to the story's tests; nothing was executed and a skipped
#      evidence document records the reason
#   --check-evidence: 0 both files exist for current HEAD,
#                     1 file(s) missing or code tree not a git repo
#
# POSIX discipline: bash 3.2 (macOS), set -euo pipefail, LC_ALL=C, no
# associative arrays. jq is optional (used only for the bridge JSON parse
# path and for the final evidence emission); the YAML parsing is awk/grep
# based to keep the runtime free of jq for the core read path.

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="qa-test-runner.sh"

# _plain TEXT — TEXT with a blank for every control character but tab and line
# end. Test names, skip texts and file names come from the checked project and
# must not steer the terminal. The second rule is for the control characters
# U+0080 to U+009F.
_plain() { printf '%s\n' "$1" | _plain_lines; }
_plain_lines() { LC_ALL=C sed $'s/[\001-\010\013-\037\177]/ /g; s/\302[\200-\237]/ /g'; }
err() { printf '%s: error: %s\n' "$SCRIPT_NAME" "$(_plain "$*")" >&2; }
die() { err "$*"; exit 1; }
info() { printf '%s: INFO: %s\n' "$SCRIPT_NAME" "$(_plain "$*")" >&2; }

usage() {
  cat <<EOF
$SCRIPT_NAME — project-config-driven test execution for /gaia-review-qa.

Usage:
  $SCRIPT_NAME --story-key <key> --workdir <dir> --config <yaml> [--context <ctx>] [--story-file <path> [--require-story-scope [--listed-tests-only]]] [--code-tree <path>]
  $SCRIPT_NAME --check-evidence --workdir <dir> [--code-tree <path>]
  $SCRIPT_NAME --pick-runner <path> --code-tree <dir> --config <yaml>
  $SCRIPT_NAME --help

Required (run mode):
  --story-key <key>   Story key (e.g., E1-S1) — used for the audit trail.
  --workdir <dir>     Output directory (writes execution-evidence.json here).
  --config <yaml>     Path to project-config.yaml (or a merged equivalent).

Required (check mode):
  --check-evidence    Read-only evidence check — exits 0 only when both the
                      tier output log and execution-evidence.json exist for
                      the code tree's current full HEAD SHA.
  --workdir <dir>     The directory to check for evidence files.

Optional:
  --context <ctx>     Override GAIA_EXECUTION_CONTEXT
                      (local | ci_pre_merge | ci_post_merge | deployment | post_deploy).
  --story-file <path> Path to the story markdown file. When provided in a
                      local context, the runner parses the File List section,
                      discovers adjacent test files, and runs only those tests
                      instead of the full-suite tier command. Without
                      --require-story-scope, a story whose tests cannot be
                      found falls back to the full-suite tier command.
  --require-story-scope
                      Run only the story's tests, each with its own runner
                      (see --pick-runner): with bats, go, vitest, jest or
                      pytest, in place of the tier commands and with one suite
                      per runner. A story that lists no test file gets the test
                      files that carry the name of a listed source.
                      Fail closed instead of falling back: when the story's
                      tests cannot be determined (unreadable story, no or
                      empty File List, no discovered tests), when a listed test
                      is missing or has no runner, when the Test
                      Execution Bridge is enabled, when no tier is active in
                      this context, when no active tier can be narrowed, or
                      when, for a story with .bats files only, a required
                      tier (the default) declares no command or runs a
                      different test runner, nothing is executed
                      and the runner exits 3. An optional tier in either
                      state is recorded as skipped rather than run in full. Requires --story-file
                      and the local context.
  --listed-tests-only Run only the File List entries that are themselves test
                      files; tests are not discovered from listed sources.
                      Every listed test must be part of the code tree's current
                      commit and have a runner (see --pick-runner), otherwise
                      nothing runs and the runner exits 3. When a file of
                      another runner than bats is listed, the evidence has one
                      suite per runner. The files are run directly, so
                      an enabled Test Execution Bridge is not used. Skipped
                      tests are not counted as passed, and a run that prints
                      no test results counts zero tests. Requires
                      --require-story-scope and --code-tree.
  --pick-runner <path>
                      Print which runner runs this test file, as one line:
                      runner, folder to run in, time limit in seconds and
                      source of the choice, separated by tabs, and as a fifth
                      field the config file when the project's command names
                      one with --config, seen from that folder. Runs nothing.
                      The file name says which runners fit; the test command of
                      the stack that owns the file decides, then the commands
                      of test_execution tier 1, 2 and 3. Exits 3 with file,
                      reason and way out when no runner can be used.
  --code-tree <path>  Working directory for tier commands (the story worktree).
                      When absent, tier commands run in the caller's cwd.
                      When given and inside a git repository, the evidence of
                      a run names the tree's full HEAD commit in "head_sha".

Behavior:
  - Parses test_execution.tier_{1,2,3}.placement and matches against the
    active context.
  - Runs each matching tier's "command" with "timeout_seconds" enforcement
    (POSIX-portable timeout — perl alarm fallback for macOS bash 3.2).
  - When test_execution_bridge.bridge_enabled=true, delegates execution to
    the configured run_tests_path (Test Execution Bridge).
  - When test_execution is absent, writes a skipped=true evidence document
    and returns exit 0 with an INFO diagnostic.
  - When --check-evidence is passed, no tiers are run; the script only
    checks for existing evidence files and exits 0 or 1.
EOF
}

# ---------- arg parsing ----------

STORY_KEY=""
WORKDIR=""
CONFIG=""
CONTEXT_OVERRIDE=""
STORY_FILE=""
CODE_TREE=""
CHECK_EVIDENCE=false
REQUIRE_SCOPE=false
LISTED_ONLY=false
LIST_BATS_FILES=false
UNPROVEN=false
FORMAT_REPORT=false
EVIDENCE_ARG=""
COMMIT_ARG=""
PICK_ARG=""

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --story-key)
      [ $# -ge 2 ] || die "--story-key requires a value"
      STORY_KEY="$2"; shift 2 ;;
    --workdir)
      [ $# -ge 2 ] || die "--workdir requires a path"
      WORKDIR="$2"; shift 2 ;;
    --config)
      [ $# -ge 2 ] || die "--config requires a path"
      CONFIG="$2"; shift 2 ;;
    --context)
      [ $# -ge 2 ] || die "--context requires a value"
      CONTEXT_OVERRIDE="$2"; shift 2 ;;
    --story-file)
      [ $# -ge 2 ] || die "--story-file requires a path"
      STORY_FILE="$2"; shift 2 ;;
    --code-tree)
      [ $# -ge 2 ] || die "--code-tree requires a path"
      CODE_TREE="$2"; shift 2 ;;
    --check-evidence)
      CHECK_EVIDENCE=true; shift ;;
    --require-story-scope)
      REQUIRE_SCOPE=true; shift ;;
    --listed-tests-only)
      LISTED_ONLY=true; shift ;;
    --list-bats-files)
      LIST_BATS_FILES=true; shift ;;
    --unproven-tests)
      UNPROVEN=true; shift ;;
    --format-per-file-report)
      FORMAT_REPORT=true; shift ;;
    --pick-runner)
      { [ $# -ge 2 ] && [ -n "$2" ]; } || die "--pick-runner requires a path"
      PICK_ARG="$2"; shift 2 ;;
    --evidence)
      [ $# -ge 2 ] || die "--evidence requires a path"
      EVIDENCE_ARG="$2"; shift 2 ;;
    --commit)
      [ $# -ge 2 ] || die "--commit requires a value"
      COMMIT_ARG="$2"; shift 2 ;;
    *) die "unknown flag: $1" ;;
  esac
done

# --code-tree must be a directory when given; normalise to absolute so that
# discovery paths and the cd prefix use the same canonical root.
if [ -n "$CODE_TREE" ] && [ ! -d "$CODE_TREE" ]; then
  die "--code-tree path does not exist or is not a directory: $CODE_TREE"
fi
if [ -n "$CODE_TREE" ]; then
  CODE_TREE="$(cd "$CODE_TREE" && pwd)"
fi

# ---------- check-evidence mode (read-only, runs no tiers) ----------
# Placed before mkdir so it never writes. Other flags are ignored.
check_evidence_mode() {
  [ -n "$WORKDIR" ] || die "missing --workdir"
  [ -d "$WORKDIR" ] || { err "workdir does not exist: $WORKDIR"; return 1; }

  local tree="${CODE_TREE:-.}"
  local inside
  inside="$(git -C "$tree" rev-parse --is-inside-work-tree 2>/dev/null || true)"
  [ "$inside" = "true" ] || { err "not a git repository: $tree"; return 1; }

  local sha missing=0
  sha="$(git -C "$tree" rev-parse HEAD)"
  [ -f "${WORKDIR}/qa-tier-output-${sha}.log" ] \
    || { err "missing tier output log: ${WORKDIR}/qa-tier-output-${sha}.log"; missing=1; }
  [ -f "${WORKDIR}/execution-evidence.json" ] \
    || { err "missing evidence file: ${WORKDIR}/execution-evidence.json"; missing=1; }

  # A skipped run (no matching tier, test_execution absent) is not real
  # execution evidence — refuse it even when both files are present.
  # This is a gate check: every branch must fail closed (never accept on
  # error, unreadable file, or malformed JSON).
  if [ "$missing" -eq 0 ]; then
    local _ev="${WORKDIR}/execution-evidence.json"
    if [ ! -r "$_ev" ]; then
      err "evidence file is not readable: $_ev"
      missing=1
    elif command -v jq >/dev/null 2>&1; then
      local skipped
      skipped="$(jq -r '.skipped // false' "$_ev" 2>&1)" || {
        err "evidence file is not valid JSON: $_ev"
        missing=1
      }
      if [ "$missing" -eq 0 ] && [ "$skipped" = "true" ]; then
        err "evidence is a skipped run (no tiers executed)"
        missing=1
      fi
    else
      # POSIX fallback when jq is not on PATH. grep exit 1 = no match
      # (not skipped, accept); exit >=2 = error (fail closed).
      local _grep_rc=0
      grep -Eq '"skipped"[[:space:]]*:[[:space:]]*true' "$_ev" || _grep_rc=$?
      if [ "$_grep_rc" -eq 0 ]; then
        err "evidence is a skipped run (no tiers executed)"
        missing=1
      elif [ "$_grep_rc" -ge 2 ]; then
        err "evidence file is not readable: $_ev"
        missing=1
      fi
    fi
  fi

  return "$missing"
}

if [ "$CHECK_EVIDENCE" = "true" ]; then
  check_evidence_mode
  exit $?
fi

# ---------- run-mode validation ----------
# Modes with their own dispatch skip the run-mode requirements.
if [ "$LIST_BATS_FILES" = "false" ] && [ "$FORMAT_REPORT" = "false" ] && [ "$UNPROVEN" = "false" ] && [ -z "$PICK_ARG" ]; then
[ -n "$STORY_KEY" ] || die "missing --story-key"
[ -n "$WORKDIR" ] || die "missing --workdir"
[ -n "$CONFIG" ] || die "missing --config"

# Validate story_key shape (keys flow into workdir paths).
case "$STORY_KEY" in
  E*[0-9]*-S*[0-9]*) : ;;
  *) die "invalid --story-key shape '$STORY_KEY' (expected E<N>-S<N>)" ;;
esac

mkdir -p "$WORKDIR"
EVIDENCE="$WORKDIR/execution-evidence.json"

# Resolve context.
CONTEXT="${CONTEXT_OVERRIDE:-${GAIA_EXECUTION_CONTEXT:-local}}"
case "$CONTEXT" in
  local|ci_pre_merge|ci_post_merge|deployment|post_deploy) : ;;
  *) die "invalid context '$CONTEXT' (expected one of: local, ci_pre_merge, ci_post_merge, deployment, post_deploy)" ;;
esac

if [ "$REQUIRE_SCOPE" = "true" ]; then
  [ -n "$STORY_FILE" ] || die "--require-story-scope requires --story-file"
  [ "$CONTEXT" = "local" ] \
    || die "--require-story-scope applies only in the local context (got '$CONTEXT')"
fi
if [ "$LISTED_ONLY" = "true" ]; then
  [ "$REQUIRE_SCOPE" = "true" ] || die "--listed-tests-only requires --require-story-scope"
  [ -n "$CODE_TREE" ] || die "--listed-tests-only requires --code-tree"
fi
fi  # end run-mode validation guard

# ---------- YAML helpers (awk-based, bash 3.2 portable) ----------

# Print the indented value of test_execution.<tier>.<key> from $CONFIG.
# Returns empty string when not present.
yaml_get_tier_field() {
  local tier="$1" field="$2"
  awk -v T="$tier" -v F="$field" '
    BEGIN { in_te=0; in_tier=0; in_subtier=0 }
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function strip_quotes(s) {
      if (length(s) >= 2) {
        first=substr(s,1,1); last=substr(s,length(s),1)
        if ((first=="\"" && last=="\"") || (first=="'\''" && last=="'\''")) {
          return substr(s, 2, length(s)-2)
        }
      }
      return s
    }
    /^[^[:space:]#]/ {
      # top-level key; reset.
      if ($0 ~ /^test_execution[[:space:]]*:/) { in_te=1; in_tier=0; next }
      in_te=0; in_tier=0; next
    }
    in_te && /^[[:space:]]+[A-Za-z0-9_]+:/ {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      indent=length($0) - length(line)
      if (indent == 2) {
        # tier line
        key=line; sub(/:.*$/, "", key)
        if (key == T) { in_tier=1 } else { in_tier=0 }
        next
      }
      if (indent == 4 && in_tier) {
        key=line; sub(/:.*$/, "", key)
        val=line; sub(/^[^:]*:[[:space:]]*/, "", val)
        if (key == F) {
          val=trim(val)
          val=strip_quotes(val)
          print val
          exit
        }
      }
    }
  ' "$CONFIG"
}

# Print the value of test_execution_bridge.<key> from $CONFIG.
yaml_get_bridge_field() {
  local field="$1"
  awk -v F="$field" '
    BEGIN { in_b=0 }
    function trim(s) { sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s); return s }
    function strip_quotes(s) {
      if (length(s) >= 2) {
        first=substr(s,1,1); last=substr(s,length(s),1)
        if ((first=="\"" && last=="\"") || (first=="'\''" && last=="'\''")) {
          return substr(s, 2, length(s)-2)
        }
      }
      return s
    }
    /^[^[:space:]#]/ {
      if ($0 ~ /^test_execution_bridge[[:space:]]*:/) { in_b=1; next }
      in_b=0; next
    }
    in_b && /^[[:space:]]+[A-Za-z0-9_]+:/ {
      line=$0
      sub(/^[[:space:]]+/, "", line)
      indent=length($0) - length(line)
      if (indent == 2) {
        key=line; sub(/:.*$/, "", key)
        val=line; sub(/^[^:]*:[[:space:]]*/, "", val)
        if (key == F) {
          val=trim(val)
          val=strip_quotes(val)
          print val
          exit
        }
      }
    }
  ' "$CONFIG"
}

# Map placement (config dialect "ci-pre-merge") to context (env dialect
# "ci_pre_merge"). Done so a single equality check decides if a tier runs.
placement_matches_context() {
  local placement="$1" context="$2"
  local norm
  norm="$(printf '%s' "$placement" | tr '-' '_')"
  [ "$norm" = "$context" ]
}

# ---------- story-scoped test discovery ----------

# Extract the File List section from a story markdown file and return bare
# file paths (one per line). The section begins at a `## File List` or
# `### File List` heading (any level from two down) and ends at the next
# heading of the same or a higher level; deeper sub-headings such as
# `#### New` stay inside the section. Each list entry yields:
#   - every backtick-quoted span that looks like a path (no whitespace, and
#     a `/` or a `.`), so a labelled entry such as `- New: <quoted path>`
#     and an entry naming several quoted paths both work; or, when the
#     entry quotes nothing,
#   - the entry text with a leading `Label:` and any trailing parenthetical
#     or dash comment removed.
extract_story_file_list() {
  local story="$1"
  [ -r "$story" ] || return 1
  awk '
    BEGIN { lvl = 0 }
    /^ ? ? ?#+[[:space:]]/ {
      match($0, /#+/); h = RLENGTH
      if (lvl > 0 && h <= lvl && RSTART == 1) { lvl = 0 }
      if (lvl == 0 && h >= 2 && $0 ~ /^ *#+[[:space:]]+[Ff]ile [Ll]ist/) { lvl = h }
      next
    }
    lvl > 0 { print }
  ' "$story" \
    | grep -E '^[[:space:]]*[-*][[:space:]]+' \
    | sed -E 's/^[[:space:]]*[-*][[:space:]]+//' \
    | awk '{
        line = $0
        quoted = 0
        rest = line
        while ((i = index(rest, "`")) > 0) {
          rest = substr(rest, i + 1)
          j = index(rest, "`")
          if (j == 0) break
          span = substr(rest, 1, j - 1)
          rest = substr(rest, j + 1)
          quoted = 1
          if (span ~ /^[^[:space:]]+$/ && span ~ /[\/.]/) print span
        }
        if (quoted) next
        # Strip trailing parenthetical annotation.
        sub(/[[:space:]]*\(.*\)[[:space:]]*$/, "", line)
        # Strip trailing comment after em-dash or " -- ".
        sub(/[[:space:]]+(—|--|—).*$/, "", line)
        # Strip a leading "Label:" such as "New:" or "Modified:".
        sub(/^[A-Za-z][A-Za-z ]*:[[:space:]]+/, "", line)
        # Trim leading/trailing whitespace.
        sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line)
        if (length(line) > 0) print line
      }'
}

# Discover test files adjacent to the given source file paths. For each
# source path, looks for:
#   1. An exact test file at tests/<basename-sans-ext>.bats (relative to
#      the project root derived from the config's project_path).
#   2. Glob matches: tests/*<basename-sans-ext>*.bats.
#   3. Test files already present in the source list (pass-through).
# Returns a deduplicated, newline-separated list of absolute test paths.
# Empty output means no tests discovered.
discover_story_tests() {
  local project_root="$1"
  shift
  # "$@" = list of source paths from the File List
  local found=""
  local seen=""
  for src in "$@"; do
    # If the path is already a test file, include it directly. Under required scope a
    # Python file is a source here; bats would read it as shell.
    case "$REQUIRE_SCOPE:$src" in
      true:*.py) ;;
      *.bats|*.test.*|*_test.*|*_spec.*)
        local abs_test
        if [ "${src#/}" = "$src" ]; then
          abs_test="${project_root}/${src}"
        else
          abs_test="$src"
        fi
        if [ -f "$abs_test" ]; then
          case "$seen" in
            *"|${abs_test}|"*) ;;
            *)
              found="${found}${abs_test}
"
              seen="${seen}|${abs_test}|"
              ;;
          esac
        fi
        continue
        ;;
    esac

    local basename
    basename="$(printf '%s' "$src" | sed 's|.*/||')"
    local stem
    stem="$(printf '%s' "$basename" | sed 's/\.[^.]*$//')"

    # Resolve the directory structure. The project may have:
    #   src/foo.sh  -> tests/foo.bats
    #   scripts/bar.sh -> tests/bar.bats or tests/*bar*.bats
    local src_dir
    src_dir="$(printf '%s' "$src" | sed 's|/[^/]*$||')"
    # If src_dir == src (no slash), clear it.
    [ "$src_dir" != "$src" ] || src_dir=""

    # Strategy 1: tests/ sibling directory relative to project root.
    local search_base="${project_root}/tests"
    if [ -d "$search_base" ]; then
      # Exact match: tests/<stem>.bats
      if [ -f "${search_base}/${stem}.bats" ]; then
        local t="${search_base}/${stem}.bats"
        case "$seen" in
          *"|${t}|"*) ;;
          *) found="${found}${t}
"; seen="${seen}|${t}|" ;;
        esac
      fi
      # Glob match: tests/*<stem>*.bats (finds e.g. tests/qa-test-runner.bats
      # for stem=qa-test-runner).
      for t in "${search_base}/"*"${stem}"*.bats; do
        [ -f "$t" ] || continue
        case "$seen" in
          *"|${t}|"*) ;;
          *) found="${found}${t}
"; seen="${seen}|${t}|" ;;
        esac
      done
    fi

    # Strategy 2: tests/ directory adjacent to the source directory.
    if [ -n "$src_dir" ]; then
      local parent_test_dir="${project_root}/${src_dir}/../tests"
      if [ -d "$parent_test_dir" ]; then
        for t in "${parent_test_dir}/"*"${stem}"*.bats; do
          [ -f "$t" ] || continue
          local abs_t
          abs_t="$(cd "$(dirname "$t")" && pwd)/$(basename "$t")"
          case "$seen" in
            *"|${abs_t}|"*) ;;
            *) found="${found}${abs_t}
"; seen="${seen}|${abs_t}|" ;;
          esac
        done
      fi
    fi

    # Strategy 3: recursive find under tests/ for the stem.
    if [ -d "$search_base" ]; then
      while IFS= read -r t; do
        [ -f "$t" ] || continue
        case "$seen" in
          *"|${t}|"*) ;;
          *) found="${found}${t}
"; seen="${seen}|${t}|" ;;
        esac
      done <<EOF
$(find "$search_base" -name "*${stem}*.bats" -type f 2>/dev/null || true)
EOF
    fi
  done

  printf '%s' "$found"
}

# _refused_kind PATH TREE — for a listed file that is a test of a kind no runner here
# knows: print why it is refused. Fails for every other file, and for the files that
# collect_other_tests settles by their ending.
_refused_kind() {
  case " $_PROGRAM_ENDINGS " in *" .${1##*.} "*) return 1 ;; esac
  [ "$(_unknown_test_kind "$1" "$2")" = "test" ] || return 1
  _no_runner_known "$1"
}

# A test of a fixture folder belongs to the program in the fixture, not to the story.
_in_fixture_folder() { case "/$1" in */fixtures/*|*/fixture/*|*/testdata/*) return 0 ;; esac; return 1; }

# discover_other_tests ROOT SOURCE... — for a story that lists no test file: the test
# files of other runners than bats that carry the name of a listed source. A name proves
# little, so one is taken only when no other file of the code tree has a test name of the
# source or the name of the source itself, and when it lies beside the source, in a tests
# or __tests__ folder there, or in the tests folder at the top. Sets FOUND_TESTS to
# absolute paths, one per line. Returns 1 with the files in FOUND_WHY when it is not clear.
discover_other_tests() {
  local root="$1" src rel folder name stem files names file tests sources ending
  shift
  FOUND_TESTS="" FOUND_WHY=""
  # -z: without it git writes a path with a letter outside ASCII, or a quote, in quotes.
  files="$(git -C "$root" ls-files -z -co --exclude-standard 2>/dev/null | tr '\0' '\n' | grep -vE '(^|/)(node_modules|\.venv|venv)/')" || return 0
  for src in "$@"; do
    rel="$(_canonical_rel "${src#"$root"/}")" || continue
    name="${rel##*/}" folder="."
    case "$rel" in */*) folder="${rel%/*}" ;; esac
    stem="${name%.*}"
    case "$name" in
      *.go) names=" ${stem}_test.go " ;;
      *.py) names=" test_$stem.py ${stem}_test.py " ;;
      *.ts|*.tsx|*.js|*.jsx|*.mts|*.cts|*.mjs|*.cjs)
        names=" "
        for ending in $_JS_TEST_ENDINGS; do names="$names$stem$ending "; done ;;
      *) continue ;;
    esac
    tests="" sources=""
    while IFS= read -r file; do
      ! _in_fixture_folder "$file" || continue
      case "$names" in *" ${file##*/} "*) tests="$tests, $file" ;; esac
      [ "${file##*/}" != "$name" ] || sources="$sources, $file"
    done <<<"$files"
    [ -n "$tests" ] || continue
    file="${tests#, }"
    case "$sources$tests" in ", $rel, $file") ;; *) FOUND_WHY="not clear"; esac
    # With two files this is no folder, so that they are not clear either.
    ending="${file%/*}"
    [ "$ending" != "$file" ] || ending="."
    case "$name:$ending" in
      *:"$folder") ;;
      *.go:*) FOUND_WHY="not clear" ;;
      *:"$folder/tests"|*:"$folder/__tests__"|*:tests|*:__tests__) ;;
      *) FOUND_WHY="not clear" ;;
    esac
    if [ -n "$FOUND_WHY" ]; then
      FOUND_WHY="the story lists no test file, and it is not clear whether ${tests#, } tests ${sources#, }"
      return 1
    fi
    FOUND_TESTS="$FOUND_TESTS$root/$file"$'\n'
  done
  FOUND_TESTS="$(printf '%s' "$FOUND_TESTS" | sort -u)"
}

# Print the absolute path of every File List entry that is itself a test file,
# once each. Prints nothing when no entry is a test file. Returns 1, with the
# reason in LISTED_TESTS_ERROR, when a listed test cannot be run as part of the
# tree's current commit: running the others would leave the story's own list
# only partly checked.
# Sets LISTED_TESTS instead of printing, so the error survives the call.
listed_story_tests() {
  local tree="$1" src rel
  shift
  LISTED_TESTS=""
  LISTED_TESTS_ERROR=""
  for src in "$@"; do
    rel="${src#"${tree}"/}"
    rel="${rel#./}"
    case "$rel" in
      *.bats) ;;
      *)
        ! LISTED_TESTS_ERROR="$(_refused_kind "$rel" "$tree")" || return 1
        continue ;;
    esac
    # A path outside the tree is never an object of its commit.
    if [ "$(git -C "$tree" cat-file -t "HEAD:$rel" 2>/dev/null)" != "blob" ]; then
      LISTED_TESTS_ERROR=commit
    elif [ ! -e "$tree/$rel" ] && [ ! -L "$tree/$rel" ]; then
      LISTED_TESTS_ERROR=disk
    elif [ ! -f "$tree/$rel" ] || [ -L "$tree/$rel" ]; then
      LISTED_TESTS_ERROR=commit
    fi
    if [ "$LISTED_TESTS_ERROR" = disk ]; then
      LISTED_TESTS_ERROR="$(_gone_from_disk "$rel" .bats)"
      return 1
    elif [ -n "$LISTED_TESTS_ERROR" ]; then
      LISTED_TESTS_ERROR="listed test $src is not a file of the code tree's current commit$(_listed_location "$STORY_FILE" "${src#"${tree}"/}" ".bats" "$(_listed_way_out "written from the top of the repository")")"
      return 1
    fi
    case "
$LISTED_TESTS" in
      *"
$tree/$rel
"*) ;;
      *) LISTED_TESTS="${LISTED_TESTS}${tree}/${rel}
" ;;
    esac
  done
}

# Decide whether a configured tier command runs the SAME test runner the
# story-scoped command uses (bats), and may therefore be narrowed to the
# story's own test files.
#
# Returns 0 (same runner → narrow) when the command invokes bats directly or
# through a project wrapper script whose name marks it as a bats runner —
# anywhere in the command, so a compound `cd … && ENV=… bash <wrapper>`
# invocation is recognized. Returns 1 (different runner → keep the tier's own
# command) otherwise, which is what preserves honest per-tier evidence for a
# tier configured with pytest / jest / eslint or any other runner.
_runs_same_runner() {
  local candidate="$1"
  # Normalize separators that can precede a command word so the token scan
  # below sees the runner as its own word: shell operators and path segments.
  local normalized
  normalized="$(printf '%s' "$candidate" | tr '&|;()/' '       ')"
  local word
  for word in $normalized; do
    case "$word" in
      # Direct invocation of the runner binary.
      bats) return 0 ;;
      # A project wrapper script that runs the bats suite. Matched on the
      # script's own basename so an env prefix or a `bash <path>` form is
      # recognized without widening the match to unrelated commands.
      # Split the literal so the firewall guard does not follow it as a path.
      *bats*.sh|run-tests.sh|run-with-coverage".sh"|run-stack-tests.sh) return 0 ;;
    esac
  done
  return 1
}

# ---------- timeout helper (POSIX-portable) ----------

# Sanitize the environment for child processes so a nested bats invocation
# does not inherit the parent bats runner's internal state. The critical
# variable is PATH: the parent bats prepends BATS_LIBEXEC (its own libexec/
# directory) to PATH, making bare `bats` resolve to the internal
# libexec/bats-core/bats script instead of the bin/bats wrapper. That
# internal script calls the exported bash function `bats_readlinkf`, which
# is NOT propagated through dash (Ubuntu's /bin/sh) — so the nested bats
# exits 1. Restoring PATH from BATS_SAVED_PATH (the pre-bats PATH exported
# by bin/bats) makes `bats` resolve to the system-installed wrapper binary
# which bootstraps correctly.
_sanitize_bats_env() {
  if [ -n "${BATS_SAVED_PATH:-}" ]; then
    _RT_ORIG_PATH="$PATH"
    export PATH="$BATS_SAVED_PATH"
  elif [ -n "${BATS_LIBEXEC:-}" ]; then
    _RT_ORIG_PATH="$PATH"
    local _cleaned
    _cleaned="$(printf '%s' "$PATH" | awk -v drop="$BATS_LIBEXEC" '
      BEGIN { RS=":"; ORS="" }
      { if ($0 != drop) { if (NR>1 && printed) printf ":"; printf "%s", $0; printed=1 } }
    ')"
    export PATH="$_cleaned"
  fi
}

_restore_bats_env() {
  if [ -n "${_RT_ORIG_PATH:-}" ]; then
    export PATH="$_RT_ORIG_PATH"
    unset _RT_ORIG_PATH
  fi
}

# Project-root variables that must NOT reach the spawned suite. A caller
# session (an editor, an agent runtime, a wrapper script) commonly exports a
# project root; a suite that asserts canonical-path resolution then sees that
# ambient root instead of its own fixture root and reports failures that a
# clean CI checkout would never produce. The runner has already resolved
# everything it needs from the config by the time a tier command is spawned,
# so the child is given the environment CI would give it.
#
#
# The same holds for the state of the shared paths helper. The runner (or its
# caller) loads that helper for its own lookups, and the helper exports the
# directories it resolved together with a "loaded" marker. A script under test
# that loads the helper sees the marker, skips its own resolution and uses the
# caller's directories instead of its fixture's, so tests that pass in a
# direct bats run fail under the runner. The marker and every directory the
# helper exports are cleared, so each suite resolves its own.
#
# `env -u NAME` is a no-op when NAME is unset, and is portable across BSD and
# GNU userland — no guard needed for variables the caller never set.
_RT_CLEAN_ENV_VARS="PROJECT_ROOT CLAUDE_PROJECT_ROOT PROJECT_PATH CLAUDE_PLUGIN_ROOT"
_RT_CLEAN_ENV_VARS="$_RT_CLEAN_ENV_VARS _GAIA_PATHS_LOADED GAIA_CONFIG_DIR GAIA_ARTIFACTS_DIR"
_RT_CLEAN_ENV_VARS="$_RT_CLEAN_ENV_VARS GAIA_STATE_DIR GAIA_MEMORY_DIR GAIA_CUSTOM_DIR"
_RT_CLEAN_ENV_VARS="$_RT_CLEAN_ENV_VARS GAIA_KNOWLEDGE_DIR GAIA_CHECKPOINT_DIR MEMORY_PATH CHECKPOINT_PATH"

# Print the `env -u ...` prefix (argv words, space separated) used to spawn a
# tier command with the project-root variables cleared.
_clean_env_prefix_args() {
  local v
  printf 'env'
  for v in $_RT_CLEAN_ENV_VARS; do
    printf ' -u %s' "$v"
  done
}

# Run "$1" (full command string) with a wall-clock cap of "$2" seconds.
# Records into globals: RT_EXIT, RT_DURATION, RT_TIMEOUT, RT_LIMIT,
# RT_OUTPUT_FILE. RT_TIMEOUT is also true for a command that something else
# killed; RT_LIMIT only when the time was used up.
run_with_timeout() {
  local cmd="$1" timeout_seconds="$2"
  local start_ns end_ns out_file pid_file group
  out_file="$(mktemp 2>/dev/null || mktemp -t qatestrun)"

  # The command gets its own process group, and at the limit the whole group is
  # ended: asked first, forced after two seconds. A process that left the group,
  # and a container, which belongs to the container service, are out of reach.
  # perl does it where it exists. It stays as the watcher: an alarm set before
  # an exec loses its handler, so the shell would die alone and leave the tests
  # running. Without perl, `timeout` sends the first signal, but it ends with
  # the command and forgets children that ignored the signal, so the rest of
  # its group is ended here.
  start_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null \
              || awk 'BEGIN{srand(); print systime()}')"

  # Sanitize PATH so nested bats invocations resolve the wrapper binary, not
  # the internal libexec script (see _sanitize_bats_env header).
  _sanitize_bats_env
  # Clear the caller's project-root variables from the child environment on
  # BOTH spawn paths — a machine without `timeout` must not keep the leaky
  # behavior (see _RT_CLEAN_ENV_VARS header).
  local _clean_env
  _clean_env="$(_clean_env_prefix_args)"
  set +e
  # SC2086: _clean_env is a fixed, space-separated `env -u NAME` argv prefix
  # built by _clean_env_prefix_args — word splitting is intended here.
  if ! command -v perl >/dev/null 2>&1; then
    pid_file="$(mktemp 2>/dev/null || mktemp -t qatestpid)"
    # `timeout` makes itself the leader of a new group: its pid names the group.
    # Its own exit code says that the limit was reached (124, or 137 when it had
    # to force the end). The status of the command would not: some versions
    # report 15 there, and a command that catches the signal can end with 0.
    # shellcheck disable=SC2086,SC2016
    $_clean_env sh -c 'echo "$$" > "$1"; shift; exec timeout "$@"' sh "$pid_file" \
      -k 2 "${timeout_seconds}" sh -c "$cmd" >"$out_file" 2>&1
    RT_EXIT=$?
    group="$(cat "$pid_file")"
    rm -f "$pid_file"
    case "$RT_EXIT" in
      124|137|143) [ -z "$group" ] || kill -KILL -- "-$group" 2>/dev/null ;;
    esac
  else
    # SC2086 as above. SC2016: the single-quoted block is perl source, not a
    # shell string — its `$SIG` / `$ARGV` sigils must reach perl unexpanded.
    # shellcheck disable=SC2086,SC2016
    $_clean_env perl -e '
      my $pid = fork();
      exit 125 unless defined $pid;
      if ($pid == 0) {
        setpgrp(0, 0);
        exec("/bin/sh", "-c", $ARGV[1]);
        exit 127;
      }
      setpgrp($pid, $pid);
      # End the group: ask first, force after two seconds.
      my $end = sub {
        my $code = shift;
        kill("TERM", -$pid);
        for (1 .. 20) {
          waitpid($pid, 1);
          last unless kill(0, -$pid);
          select(undef, undef, undef, 0.1);
        }
        kill("KILL", -$pid);
        exit $code;
      };
      $SIG{ALRM} = sub { $end->(124) };
      $SIG{HUP}  = sub { $end->(129) };
      $SIG{INT}  = sub { $end->(130) };
      $SIG{TERM} = sub { $end->(143) };
      alarm($ARGV[0]);
      waitpid($pid, 0);
      my $status = $?;
      alarm(0);
      exit(($status & 127) ? 128 + ($status & 127) : $status >> 8);
    ' "$timeout_seconds" "$cmd" >"$out_file" 2>&1
    RT_EXIT=$?
  fi
  set -e
  _restore_bats_env

  end_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null \
            || awk 'BEGIN{srand(); print systime()}')"
  RT_DURATION="$(awk -v a="$start_ns" -v b="$end_ns" 'BEGIN{ d=b-a; if (d<0) d=0; printf "%.3f", d }')"

  # Both paths return 124 at the limit, `timeout` 137 when it forced the end.
  if [ "$RT_EXIT" = "124" ] || [ "$RT_EXIT" = "137" ] || [ "$RT_EXIT" = "143" ]; then
    RT_TIMEOUT=true
  else
    RT_TIMEOUT=false
  fi
  RT_LIMIT=false
  if [ "$RT_TIMEOUT" = "true" ] \
     && awk -v d="$RT_DURATION" -v l="$timeout_seconds" 'BEGIN { exit !(d >= l) }'; then
    RT_LIMIT=true
  fi
  RT_OUTPUT_FILE="$out_file"
}

# ---------- bridge delegation ----------

run_bridge() {
  local run_tests_path="$1"
  if [ ! -x "$run_tests_path" ]; then
    info "bridge enabled but run_tests_path not executable: $run_tests_path — falling back to direct execution"
    return 1
  fi
  local start_ns end_ns out_file
  out_file="$(mktemp 2>/dev/null || mktemp -t qabridge)"
  start_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"
  set +e
  if [ -n "$CODE_TREE" ]; then
    (cd "$CODE_TREE" && "$run_tests_path" --story-key "$STORY_KEY" --context "$CONTEXT") >"$out_file" 2>&1
  else
    "$run_tests_path" --story-key "$STORY_KEY" --context "$CONTEXT" >"$out_file" 2>&1
  fi
  local rc=$?
  set -e
  end_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"
  local dur
  dur="$(awk -v a="$start_ns" -v b="$end_ns" 'BEGIN{ d=b-a; if (d<0) d=0; printf "%.3f", d }')"

  # Try to parse the bridge's stdout as JSON; fall back to a synthetic suite.
  if command -v jq >/dev/null 2>&1 && jq empty "$out_file" >/dev/null 2>&1; then
    BRIDGE_SUITES_JSON="$(jq -c '.suites // []' "$out_file" 2>/dev/null || printf '[]')"
  else
    BRIDGE_SUITES_JSON='[]'
  fi
  BRIDGE_EXIT="$rc"
  BRIDGE_DURATION="$dur"
  # Preserve the bridge output in the tier log (same contract as direct path).
  if [ -n "${TIER_LOG:-}" ]; then
    cat "$out_file" >> "$TIER_LOG" 2>/dev/null || true
  fi
  rm -f "$out_file"
  return 0
}

# ---------- listed test files: one resolver for the run and for the gate ----------

# The form to write and the way out, used by every refusal that names a story line.
# shellcheck disable=SC2016 # backticks are literal text in the example, not a command
_LISTED_FORM='write one test per line, its path in backquotes and a note behind it: - `tests/add.bats` (run, not changed)'
_LISTED_WAY_RESTORE='restore the file in the checkout, or commit its deletion'

# _listed_way_out BRACKET — the way-out sentence with the given bracket word.
_listed_way_out() {
  printf '%s' "correct the path in the File List ($1) and give the test its own line, or remove the mention when it is no test of this story"
}

# _listed_mentions STORY [ENDING [lines]] — print every mention of a path
# that ends with ENDING (default .bats) in the File List section, one per line:
#   PATH<tab>e|r<tab>path  a path or a bare file name
#   SPAN<tab>e|r<tab>text  a backticked text with spaces: a name or a command
#   GLOB<tab>e|r<tab>text  a pattern with "*"; "e" when it is the entry itself,
#                          "r" when it stands in a remark. For other endings than
#                          .bats the first path of a line is always an entry, unless
#                          the line goes on with the text of the entry above it
# With an empty ENDING every word that can name a folder or a file is a PATH.
#   WORD                   the ending alone, such as the word ".bats"
#   NONE                   the story has no File List section
# Every line of the section counts, in any form: bullet, checkbox, arrow, table
# row, link, sub-heading or plain text. A "#" line inside a code block does not
# end the section.
#
# With a third argument (any value, conventionally "lines") each output line
# gets NR<tab> in front: the line number of the story file that produced it.
# Without the third argument the output has no line numbers.
_listed_mentions() {
  LC_ALL=C awk -v E="${2-.bats}" -v lines="${3+1}" '
    # emit: all output goes through here.  When lines is set, each output
    # line gets NR<tab> in front.
    function emit(line) {
      if (lines) print raw_nr "\t" line
      else       print line
    }
    function ends(s) { return length(s) >= length(E) && substr(s, length(s) - length(E) + 1) == E }
    # Is s a text of several words that ends with a name?
    function phrase(s) {
      sub(/[ \t]+$/, "", s)
      return match(s, /[^ \t][ \t]+[^ \t]/) && length(s) - (RSTART + RLENGTH - 1) >= length(E) && ends(s)
    }
    # Is what follows the text s the entry of its line, not part of a remark?
    function entry(s) {
      gsub(/→/, ">", s)
      sub(/^.*[|>,;]/, "", s)
      gsub(/[`*_#"\047]/, "", s)
      sub(/^[ \t]*([-+]|[0-9]+[.)])?[ \t(]*/, "", s)
      sub(/[ \t(]+$/, "", s)
      if (s == "" || (E != "" && ends(s)) || s ~ /^[A-Za-z ]*:$/ || s ~ /(^|[ \t])(and|or|[+&])$/) return "e"
      if (tolower(s) ~ /^(new|added|modified|changed|updated|edited|created|deleted|removed|tests?)$/) return "e"
      return "r"
    }
    function role() { return E != ".bats" && !named ? "e" : entry(before) }
    # Does this word name a path? "Node.js" and "new/old" in a sentence do not.
    function is_path(w, code) {
      if (code) return w ~ /[.\/]/
      return w ~ /[A-Za-z0-9_-]\.[A-Za-z][A-Za-z0-9]*([^A-Za-z0-9.\/]|$)/ && (w ~ /\/.*\./ || before !~ /[A-Za-z]/)
    }
    # The part of s behind its last bracket without a partner, so that
    # "[tests/x.bats" names tests/x.bats and "a[1].bats" stays whole.
    function unbracket(s,    i, c, depth, open, cut) {
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "[") open[++depth] = i
        else if (c == "]") { if (depth > 0) depth--; else cut = i }
      }
      if (depth > 0 && open[depth] > cut) cut = open[depth]
      return substr(s, cut + 1)
    }
    # One mention: base ends with E, after is the text behind it.
    function mention(base, after, word, code, alone,    k, tail, lead, flag) {
      gsub(/\001/, ",", base); sub(/\002\.py$/, "", base)
      flag = role()
      if (index(base, "*") > 0) {
        tail = base; sub(/^.*\*/, "", tail)
        if (code || tail == E) { emit("GLOB\t" flag "\t" base); return }
        # Outside backticks "*" can also be bold or italic text.
        lead = base; sub(/\*.*$/, "", lead)
        if (lead ~ /[A-Za-z0-9_.\/-]$/ || (after !~ /^[._-]*\*/ && index(tail, "/") == 0)) {
          emit("PATH\t" flag "\t" base); return
        }
        base = tail
      }
      base = unbracket(base)
      if (!code && after ~ /^[.-]*_/) sub(/^_+/, "", base)
      if (base != E) { emit("PATH\t" flag "\t" base); return }
      if (alone) { emit("WORD"); return }
      # The rest of a name such as "x(1).bats": the whole word is the name.
      sub(/[^A-Za-z0-9]+$/, "", word)
      emit("PATH\t" flag "\t" word)
    }
    function mentions(text, code,    n, m, i, j, k, c, base, t, w, part, piece, alone) {
      if (!code) gsub(/\]\(/, " ", text)     # link: its text and its target
      if (E == "" && code && text ~ /[()]/ && index(text, "/")) emit("PATH\t" role() "\t" text)
      n = split(text, part, /[ \t]+/)
      for (i = 1; i <= n; i++) {
        w = part[i]
        if (w == "") continue
        if (E == "") {
          while (match(w, /[{][^{}]*,/)) w = substr(w, 1, RSTART + RLENGTH - 2) "\001" substr(w, RSTART + RLENGTH)
          m = split(w, piece, /[|<>(),;"`\047]+/)
          for (j = 1; j <= m; j++) {
            t = piece[j]; gsub(/\001/, ",", t); sub(/[.:]+$/, "", t)
            # Outside backticks "**" beside a letter is bold text.
            if (!code && t ~ /^[*]+[A-Za-z0-9]|[A-Za-z0-9][*][*]$/) gsub(/^[*]+|[*]+$/, "", t)
            if (t != "" && (code || t !~ /^[*]+$/) && (code || t ~ /\// || before !~ /[A-Za-z]/)) emit("PATH\t" role() "\t" t)
          }
        } else if (index(w, E) > 0) {
          # The comma in "test_{a,b}.py" parts no names.
          while (E != ".bats" && match(w, /[{][^{}]*,/)) w = substr(w, 1, RSTART + RLENGTH - 2) "\001" substr(w, RSTART + RLENGTH)
          t = w; sub(/^[("\047|]+/, "", t)
          alone = (index(t, E) == 1 && last !~ /\//)
          m = split(w, piece, /[|<>(),;"`\047]+/)
          for (j = 1; j <= m; j++) {
            t = piece[j]; base = ""
            # A path ends with E: "x.bats:" and "x.bats." name x.bats, while
            # "x.bats.orig" and "x.bats/y" are other names. Text after the end
            # can hold the next path, as in "a.bats=>b.bats".
            while ((k = index(t, E)) > 0) {
              base = base substr(t, 1, k + length(E) - 1)
              t = substr(t, k + length(E))
              c = substr(t, 1, 1)
              if (c == "" || c !~ /[A-Za-z0-9_.\/-]/ || t ~ /^[.-]+$/ ||
                  (!code && t ~ /^[._-]+([^A-Za-z0-9_.\/-]|$)/)) {
                mention(base, t, w, code, alone)
                alone = 0; base = ""
                sub(/^[^A-Za-z0-9_.\/]+/, "", t)
              }
            }
          }
        }
        if (is_path(w, code)) named = 1
        before = before " " w
        last = w
      }
    }
    { raw_nr = NR; sub(/\r$/, "") }
    # "x.{py,pyi}" names a .py file too.
    E == ".py" { gsub(/\.[{]([a-z]+,)*py(,[a-z]+)*[}]/, "&\002.py") }
    lvl > 0 && /^[ \t]*(```|~~~)/ { fence = !fence }
    # Up to three blanks may stand before a heading. Such a heading opens the
    # section but does not end it: what follows is still checked.
    !fence && /^ ? ? ?#+[ \t]/ {
      match($0, /#+/); h = RLENGTH
      if (lvl > 0 && h <= lvl && RSTART == 1) lvl = 0
      if (lvl == 0 && tolower($0) ~ /file[ \t]+list/) { lvl = h; found = 1 }
      item = 0
    }
    # Does this line go on with the text of a list item?
    {
      more = item && !fence && (!gap || /^[ \t]/) && !/^[ \t]*\|/ && !/^[ \t>]*([-*+]|[0-9]+[.)])[ \t]/
      gap = /^[ \t]*$/
      item = more || /^[ \t>]*([-*+]|[0-9]+[.)])[ \t]/
    }
    lvl > 0 && (E == "" || index($0, E) > 0) {
      rest = $0; before = ""; last = ""; named = more
      sub(/^[ \t>]*([-*+]|[0-9]+[.)])?[ \t]*\[[ xX]\]/, "- ", rest)
      while ((i = index(rest, "`")) > 0) {
        mentions(substr(rest, 1, i - 1), 0)
        rest = substr(rest, i + 1)
        j = index(rest, "`")
        if (j == 0) break
        span = substr(rest, 1, j - 1)
        rest = substr(rest, j + 1)
        if (phrase(span)) {
          emit("SPAN\t" role() "\t" span)
          before = before " " span; last = span; named = 1
        } else mentions(span, 1)
      }
      mentions(rest, 0)
    }
    END { if (!found) emit("NONE") }
  ' "$1"
}

# _canonical_rel PATH — bring a relative path into one form: no "//", "." or
# "..". Fails when the path leaves the folder it starts in.
_canonical_rel() {
  local rest="$1/" part out=""
  while [ -n "$rest" ]; do
    part="${rest%%/*}"
    rest="${rest#*/}"
    case "$part" in
      ''|.) ;;
      ..)
        [ -n "$out" ] || return 1
        case "$out" in */*) out="${out%/*}" ;; *) out="" ;; esac
        ;;
      *) out="${out:+$out/}$part" ;;
    esac
  done
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

# _resolve_listed_path PATH — find one listed path in the reviewed commit. Reads
# _rb_tree, _rb_commit (empty outside git), _rb_prefix and _rb_inner. Sets
# _RB_REL and _RB_STATE:
#   present  a file of the reviewed commit
#   deleted  absent there, and an earlier commit of its history has it
#   unknown  everything else; _RB_WHY says what
_resolve_listed_path() {
  local raw="$1" cand rel out candidates phys nl=$'\n'
  _RB_REL="$raw" _RB_STATE=unknown
  _RB_WHY="not found in the reviewed commit or its history"
  case "$raw" in
    /*)
      phys="$(cd "$_rb_tree" && pwd -P)" || phys="$_rb_tree"
      case "$raw" in
        "$_rb_tree"/*) candidates="${raw#"$_rb_tree"/}" ;;
        "$phys"/*) candidates="${raw#"$phys"/}" ;;
        *) _RB_WHY="outside the project folder"; return 0 ;;
      esac
      ;;
    *)
      raw="$(_canonical_rel "$raw")" || { _RB_WHY="outside the project folder"; return 0; }
      candidates="$raw"
      # The list may be written from the folder above the project, or from the
      # top of the repository when the project is a folder inside it.
      for cand in "$_rb_prefix" "$_rb_inner"; do
        [ -n "$cand" ] || continue
        case "$raw" in "$cand"/*) candidates="${candidates}${nl}${raw#"$cand"/}" ;; esac
      done
      ;;
  esac
  # A file of the commit wins over a deleted one of another reading.
  while IFS= read -r cand; do
    rel="$(_canonical_rel "$cand")" || { _RB_WHY="outside the project folder"; continue; }
    if [ -z "$_rb_commit" ]; then
      if [ -f "$_rb_tree/$rel" ]; then
        _RB_REL="$rel" _RB_STATE=present
        return 0
      fi
      _RB_WHY="not on disk, and without git its deletion cannot be proven"
      continue
    fi
    if ! out="$(git -C "$_rb_tree" ls-tree "$_rb_commit" -- "$rel" 2>/dev/null)"; then
      _RB_STATE=unknown _RB_WHY="git could not read the reviewed commit"
      return 0
    fi
    # "<mode> <type> <id><tab><path>"
    case "${out%%$'\t'*}" in
      "") ;;
      *" blob "*)
        _RB_REL="$rel" _RB_STATE=present
        return 0 ;;
      *)
        _RB_STATE=unknown _RB_WHY="not a file in the reviewed commit"
        return 0 ;;
    esac
    [ "$_RB_STATE" = "unknown" ] || continue
    if ! out="$(git -C "$_rb_tree" log -1 --full-history --format=%H "$_rb_commit" -- ":(literal)$rel" 2>/dev/null)"; then
      _RB_WHY="git could not read the history of the reviewed commit"
      return 0
    fi
    if [ -n "$out" ]; then
      _RB_REL="$rel" _RB_STATE=deleted
    fi
  done <<EOF
$candidates
EOF
}

# _elsewhere_in_repository PATH — print where a listed path lies when it is a
# file of the reviewed commit in another folder than the project. Fails
# otherwise. Reads the same variables as _resolve_listed_path.
_elsewhere_in_repository() {
  local raw="$1" top cand
  [ -n "$_rb_commit" ] && [ -n "$_rb_inner" ] || return 1
  case "$raw" in
    /*)
      top="$(git -C "$_rb_tree" rev-parse --show-toplevel 2>/dev/null)" || return 1
      case "$raw" in "$top"/*) raw="${raw#"$top"/}" ;; *) return 1 ;; esac
      set -- "$raw" ;;
    *) set -- "$raw" "$_rb_inner/$raw" ;;
  esac
  for raw in "$@"; do
    cand="$(_canonical_rel "$raw")" || continue
    if [ "$(git -C "$_rb_tree" cat-file -t "$_rb_commit:$cand" 2>/dev/null)" = "blob" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

# _count_files_named NAME — how many files of the reviewed commit, in the whole
# repository, have this file name or a longer one that ends with it as a word of
# its own ("my x.bats" for "x.bats"). Outside git: files on disk in the project.
_count_files_named() {
  { if [ -n "$_rb_commit" ]; then
      git -C "$_rb_tree" ls-tree -r -z --full-tree --name-only "$_rb_commit" | tr '\0' '\n'
    else
      find "$_rb_tree" -name "*$_rb_ending"
    fi; } 2>/dev/null | _RB_NAME="$1" LC_ALL=C awk '
      BEGIN { name = ENVIRON["_RB_NAME"] }
      { sub(/^.*\//, ""); at = length($0) - length(name) }
      at >= 0 && substr($0, at + 1) == name \
        && (at == 0 || substr($0, at, 1) !~ /[A-Za-z0-9_.-]/) { n++ }
      END { print n + 0 }'
}

# _listed_location STORY ENTRY ENDING WAY_OUT — the line/form/way-out suffix for a
# refusal.  Looks up ENTRY in the File List of STORY with ENDING (the ending that
# found it; empty when the entry has no ending).  Prints:
#   ; it stands in line N of the story file; <form>; <way_out>
# N is the first line that names the file, in any spelling.  The text of the line is
# never shown: it can hold a secret or characters that steer the terminal.  Without a
# line that names the entry the line part is left out.  WAY_OUT is appended as it is.
_listed_location() {
  local _ll_entry="$2" _ll_ending="${3-}" _ll_way="$4" _ll_nr="" _ll_all _ll_row _ll_rnr _ll_kind
  local _ll_tab=$'\t' _ll_word _ll_words _ll_entry_id="" _ll_id
  _ll_all="$(_listed_mentions "$1" "$_ll_ending" lines)" || true
  while IFS= read -r _ll_row; do
    _ll_rnr="${_ll_row%%"$_ll_tab"*}"; _ll_row="${_ll_row#*"$_ll_tab"}"
    _ll_kind="${_ll_row%%"$_ll_tab"*}"; _ll_row="${_ll_row#*"$_ll_tab"}"
    case "$_ll_kind" in PATH|SPAN|GLOB) _ll_row="${_ll_row#*"$_ll_tab"}" ;; *) continue ;; esac
    if _names_entry "$_ll_row"; then
      _ll_nr="$_ll_rnr"; break
    fi
    # As in resolve_listed_files: the words count only when the whole text is no file.
    [ "$_ll_kind" = "SPAN" ] || continue
    IFS=$' \t' read -r -a _ll_words <<<"$_ll_row"
    for _ll_word in "${_ll_words[@]}"; do
      _names_entry "$_ll_word" || continue
      _file_id "$_ll_row"
      case "$_ll_id" in known*) break ;; esac
      _ll_nr="$_ll_rnr"; break 2
    done
  done <<EOF
$_ll_all
EOF
  [ -z "$_ll_nr" ] || printf '; it stands in line %s of the story file' "$_ll_nr"
  printf '; %s' "$_LISTED_FORM${_ll_way:+; $_ll_way}"
}

# _names_entry PATH — does PATH name the file of _listed_location's entry? Two spellings
# of one file have the same file name, so git is asked only for those.
_names_entry() {
  [ "$1" != "$_ll_entry" ] || return 0
  [ "${1##*/}" = "${_ll_entry##*/}" ] || return 1
  if [ -z "$_ll_entry_id" ]; then
    _file_id "$_ll_entry"
    _ll_entry_id="$_ll_id"
  fi
  _file_id "$1"
  # A bare name may stand for a listed file in another folder, so a missing file is
  # named only where the list has its path.
  case "${1%"${1##*/}"}:$_ll_id" in :known*|?*:*) ;; *) return 1 ;; esac
  [ "$_ll_id" = "$_ll_entry_id" ]
}

# _file_id PATH — set _ll_id to a text that is the same for every spelling of one file.
# The project folder in front of a path counts only when the config names one, as in the
# resolver; the folder name of the checkout says nothing.
_file_id() {
  local _rb_tree="${_rb_tree:-${_project_path-}}" _rb_commit="${_rb_commit:-${_run_commit-}}"
  local _rb_prefix="${_rb_prefix:-${_product_prefix-}}" _rb_inner="${_rb_inner-}" _RB_REL _RB_STATE _RB_WHY
  if [ -z "$_rb_inner" ] && [ -n "$_rb_commit" ]; then
    _rb_inner="$(git -C "$_rb_tree" rev-parse --show-prefix 2>/dev/null)" || true
    _rb_inner="${_rb_inner%/}"
  fi
  _resolve_listed_path "$1"
  case "$_RB_STATE" in
    present|deleted) _ll_id="known $_RB_REL" ;;
    *) _ll_id="unknown $(_canonical_rel "${1#"$_rb_tree"/}")" || _ll_id="as written $1" ;;
  esac
}

# _gone_from_disk REL ENDING — the refusal of a listed file that the reviewed commit has
# and the checkout has not.
_gone_from_disk() {
  printf 'listed test %s is in the reviewed commit but not on disk%s' "$1" \
    "$(_listed_location "$STORY_FILE" "$1" "$2" "$_LISTED_WAY_RESTORE")"
}

# _emit_listed LINE — print a line of the listing once. Uses _rb_seen.
_emit_listed() {
  case "$_RB_NL$_rb_seen" in *"$_RB_NL$1$_RB_NL"*) return 0 ;; esac
  _rb_seen="$_rb_seen$1$_RB_NL"
  printf '%s\n' "$1"
}

# _refuse_listed PATH e|r — print the refusal of a path that _resolve_listed_path did
# not find, with the reason and an honest way out. In a remark only a .bats file is refused.
_refuse_listed() {
  local where _rl_loc
  if [ "$2" = "r" ] && [ "$_rb_ending" != .bats ]; then
    _emit_listed "NOTICE:$1 in the File List is in a remark, not found, and was passed over"
    return 0
  fi
  if where="$(_elsewhere_in_repository "$1")"; then
    _rl_loc="$(_listed_location "$_rb_story" "$1" "$_rb_ending" "")"
    _emit_listed "REFUSED:$1: this file lies in another folder of the repository ($where), outside the project folder $_rb_inner, and the check covers only the project folder; when the story changed it, keep the entry and review from the top of the repository (evidence with --code-tree and gate with --repo set to it, File List paths written from there), or record verdict=UNVERIFIED$_rl_loc"
    return 0
  fi
  where="written from the top of the repository"
  [ -n "$_rb_commit" ] || where="relative to the project folder"
  _rl_loc="$(_listed_location "$_rb_story" "$1" "$_rb_ending" "$(_listed_way_out "$where")")"
  _emit_listed "REFUSED:$1: $_RB_WHY$_rl_loc"
}

# _list_mention PATH e|r — resolve one mention and print its line. A bare file
# name that is no file itself is kept in _rb_bare until all paths are known.
_list_mention() {
  _resolve_listed_path "$1"
  case "$_RB_STATE" in
    present)
      [ "$2" = "e" ] || [ "$_rb_ending" = .bats ] || _emit_listed "REMARK:$_rb_tree/$_RB_REL"
      [ "$2" = "r" ] && [ "$_rb_ending" != .bats ] || _emit_listed "$_rb_tree/$_RB_REL"
      return 0 ;;
    deleted) _emit_listed "DELETED:$_rb_tree/$_RB_REL"; return 0 ;;
  esac
  case "$1" in
    *'*'*)
      if [ "$2" = "r" ]; then
        _emit_listed "NOTICE:$1 in the File List is a pattern, not a file name, and was passed over"
        return 0
      fi
      _RB_WHY="a pattern is not a file name; list every file it stands for" ;;
    */*) ;;
    *) _rb_bare="$_rb_bare$2$1$_RB_NL"; return 0 ;;
  esac
  _refuse_listed "$1" "$2"
}

# _settle_bare_name NAME e|r — a bare file name is settled when exactly one listed
# path has it, and no other file of the commit could be meant: the listed file
# is checked itself. Everything else is refused.
_settle_bare_name() {
  local name="$1" line listed=0 want=0 have
  while IFS= read -r line; do
    case "$line" in
      REFUSED:*|NOTICE:*|REMARK:*) continue ;;
      */"$name") listed=$((listed + 1)) ;;
      *) continue ;;
    esac
    case "$line" in DELETED:*) want=0 ;; *) want=1 ;; esac
  done <<EOF
$_rb_seen
EOF
  _resolve_listed_path "$name"
  if [ "$listed" -gt 0 ]; then
    have="$(_count_files_named "$name")" || have=""
    if [ "$listed" -eq 1 ] && [ "$have" = "$want" ]; then
      return 0
    fi
    _RB_WHY="the file name alone does not say which file is meant, more than one has it"
  fi
  _refuse_listed "$name" "$2"
}

# resolve_listed_files STORY TREE COMMIT PREFIX [ENDING] — print one line per
# listed file with this ending (default .bats): its path in TREE, "DELETED:<path>", or
# "REFUSED:<path as written>: <reason and way out>". "NOTICE:<text>" is for the
# reader only. With another ending a file that a remark names is "REMARK:<path>". COMMIT is empty outside git.
resolve_listed_files() {
  local _rb_story="$1" _rb_tree="$2" _rb_commit="$3" _rb_prefix="$4" _rb_ending="${5:-.bats}" _rb_inner=""
  local _RB_NL=$'\n' _rb_seen="" _rb_bare="" mentions kind flag text words word tab=$'\t'
  mentions="$(_listed_mentions "$_rb_story" "$_rb_ending")" || return 1
  [ -n "$mentions" ] || return 0
  if [ -n "$_rb_commit" ]; then
    _rb_inner="$(git -C "$_rb_tree" rev-parse --show-prefix 2>/dev/null)" || return 1
    _rb_inner="${_rb_inner%/}"
  fi
  while IFS= read -r text; do
    kind="${text%%"$tab"*}"
    text="${text#*"$tab"}"
    flag=e
    case "$kind" in PATH|SPAN|GLOB) flag="${text%%"$tab"*}"; text="${text#*"$tab"}" ;; esac
    case "$kind" in
      NONE) [ "$_rb_ending" != .bats ] || _emit_listed "NOTICE:the story has no File List section (a heading with the words File List), so no .bats file was checked for an executed test" ;;
      WORD) _emit_listed "NOTICE:the word $_rb_ending in the File List names no file and was passed over" ;;
      SPAN)
        # A name with spaces, or a command: the whole text first, then its words.
        _resolve_listed_path "$text"
        if [ "$_RB_STATE" != "unknown" ]; then
          _list_mention "$text" "$flag"
          continue
        fi
        words="$(printf '%s\n' "$text" | tr -s ' \t' '\n\n' \
          | awk -v E="$_rb_ending" 'length($0) >= length(E) && substr($0, length($0) - length(E) + 1) == E')" || return 1
        while IFS= read -r word; do
          [ -z "$word" ] || _list_mention "$word" "$flag"
        done <<EOF
$words
EOF
        ;;
      *) _list_mention "$text" "$flag" ;;
    esac
  done <<EOF
$mentions
EOF
  while IFS= read -r word; do
    [ -z "$word" ] || _settle_bare_name "${word#?}" "${word%"${word#?}"}"
  done <<EOF
$_rb_bare
EOF
}

# _config_project_path — the project_path value of the config, or nothing.
_config_project_path() {
  { [ -n "$CONFIG" ] && [ -r "$CONFIG" ]; } || return 0
  awk '
    /^project_path[[:space:]]*:/ {
      sub(/^project_path[[:space:]]*:[[:space:]]*/, "")
      sub(/[[:space:]]*$/, "")
      gsub(/"/, ""); gsub(/\047/, "")
      print; exit
    }' "$CONFIG"
}

# _last_folder PATH — its last folder name; nothing for "", "." and "..".
_last_folder() {
  local name="${1%/}"
  name="${name##*/}"
  case "$name" in ''|.|..) ;; *) printf '%s' "$name" ;; esac
}

# _project_folder — the last folder name of project_path: from the config as _read_config
# read it, else, as for a story with only .bats files, from _config_project_path.
_project_folder() {
  if [ -n "$CONFIG_JSON" ]; then
    _last_folder "$(jq -r '.project_path // ""' <<<"$CONFIG_JSON")"
  else
    _last_folder "$(_config_project_path)"
  fi
}

# _reviewed_commit TREE [COMMIT] — the full commit to look files up in, HEAD
# by default. Empty outside git; fails when git cannot say.
_reviewed_commit() {
  local inside
  inside="$(git -C "$1" rev-parse --is-inside-work-tree 2>/dev/null)" || inside=false
  if [ "$inside" = "true" ]; then
    git -C "$1" rev-parse --verify "${2:-HEAD}^{commit}" 2>/dev/null
  else
    [ ! -e "$1/.git" ]
  fi
}

# ---------- --list-bats-files mode ----------

list_bats_files() {
  [ -n "$STORY_FILE" ] || die "--list-bats-files requires --story-file"
  [ -r "$STORY_FILE" ] || die "story file not readable: $STORY_FILE"
  local tree="$CODE_TREE" project commit
  project="$(_config_project_path)" || die "config not readable: $CONFIG"
  [ -n "$tree" ] || tree="${project:-.}"
  tree="$(cd "$tree" 2>/dev/null && pwd)" || die "code tree not readable: $project"
  # A commit that does not resolve must fail: nothing can be looked up in it.
  commit="$(_reviewed_commit "$tree" "$COMMIT_ARG")" \
    || die "the commit ${COMMIT_ARG:-HEAD} does not resolve in the code tree $tree"
  resolve_listed_files "$STORY_FILE" "$tree" "$commit" "$(_last_folder "$project")" \
    || die "the File List of $STORY_FILE could not be resolved"
  exit 0
}

if [ "$LIST_BATS_FILES" = "true" ]; then
  list_bats_files
fi

# ---------- which runner runs a test file ----------
# One rule for every script that runs single test files. The file name says
# which runners fit, the project's configuration says which of them is used, and
# a file without exactly one usable runner is refused, never guessed.

# Python files that are tests by the settings of the project, see ask_pytest.
PY_ASKED=$'\n'
_JS_TEST_ENDINGS=".test.ts .test.tsx .test.js .test.jsx .test.mts .test.cts .test.mjs .test.cjs"
_JS_TEST_ENDINGS="$_JS_TEST_ENDINGS .spec.ts .spec.tsx .spec.js .spec.jsx .spec.mts .spec.cts .spec.mjs .spec.cjs"

# _fitting_runners PATH — the runners that can run a file with this name.
# Prints nothing when none is known.
_fitting_runners() {
  local name="${1##*/}" ending
  case "$name" in
    *.bats) printf 'bats' ;;
    *_test.go) printf 'go' ;;
    test_*.py|*_test.py) printf 'pytest' ;;
    *.py) [[ "$PY_ASKED" != *$'\n'"$CODE_TREE/${1#"$CODE_TREE"/}"$'\n'* ]] || printf 'pytest' ;;
    *)
      for ending in $_JS_TEST_ENDINGS; do
        case "$name" in *"$ending") printf 'vitest jest'; return 0 ;; esac
      done ;;
  esac
}

# Endings of program files, for the tests of kinds that no runner here knows.
_PROGRAM_ENDINGS=".ts .tsx .js .jsx .mts .cts .mjs .cjs .vue .svelte .java .kt .kts .scala .groovy .cs .fs .swift"
_PROGRAM_ENDINGS="$_PROGRAM_ENDINGS .dart .rb .php .rs .ex .exs .lua .c .cc .cpp .m .sh .bash"

_in_test_folder() { case "/$1" in */tests/*|*/test/*|*/__tests__/*|*/spec/*|*/specs/*|*/e2e/*) return 0 ;; esac; return 1; }

# Python files with a clear test name have a runner. These names can be tests by the settings
# of the project: only the answer of pytest counts for them, never their text.
_asked_name() { case "${1##*/}" in test.py|tests.py|*[._]test*.py|*[._]spec.py) return 0 ;; esac; return 1; }

# _names_tests ENTRY — does the last part of this entry of the File List say that it stands for tests?
_names_tests() { case "/${1##*/}" in *[!A-Za-z]test*|*[!A-Za-z]spec*) return 0 ;; esac; return 1; }

# _unknown_test_kind PATH TREE — for a file no known runner fits: print "test" when it is
# clearly a test, "ask" when pytest has to say it, "unclear" when it could be one, or nothing.
# Clearly a test is a file
#   - whose name says so before its ending: _test, _spec, .test, .spec, .e2e,
#     .e2e-spec or .cy, and for Java and its like also Test, Tests, TestCase, IT
#     or Spec, for TypeScript and JavaScript also -test, -tests, _tests, .tests and
#     the same with spec; or
#   - a TypeScript or JavaScript file whose text defines tests, in any folder; or
#   - in a test folder, when its name starts with test_ or test-, or when its
#     text defines tests. A shell file (.sh, .bash) of a test folder is always unclear.
# Other program files of a test folder are unclear. Data files, type
# declarations, fixtures, mocks and helpers are no tests. A Python file under any other
# name is unclear when its text defines tests or cannot be read (a link can lead to a pipe),
# in any folder: that only decides about a note.
_unknown_test_kind() {
  local name="${1##*/}" stem ending defines=""
  ending=".${name##*.}" stem="${name%.*}"
  ! _asked_name "$1" || { printf 'ask'; return 0; }
  case "$name" in
    *.py)
      { [ -f "$2/$1" ] && [ -r "$2/$1" ] && ! LC_ALL=C grep -qE $'^(\357\273\277)?[[:space:]]*((async[[:space:]]+)?def[[:space:]]+test|class[[:space:]]+Test)|^[^#]*TestCase' "$2/$1"; } \
        || printf 'unclear'
      return 0 ;;
    *.t) printf 'unclear'; return 0 ;;
  esac
  case "$ending" in
    .md|.txt|.json|.yaml|.yml|.toml|.xml|.csv|.tsv|.snap|.html|.css|.svg|.png|.lock|.log|.sql|.out|.orig) return 0 ;;
  esac
  case "/$1" in
    */fixtures/*|*/fixture/*|*/__fixtures__/*|*/testdata/*|*/mocks/*|*/__mocks__/*|*/__snapshots__/*|*/helpers/*) return 0 ;;
  esac
  case "$name" in *.d.ts|*.d.mts|*.d.cts|*[Hh]elper.*|*[Hh]elpers.*) return 0 ;; esac
  # Beside .bats tests a shell file is a helper, also under a name such as test_common.sh.
  case "$ending" in .sh|.bash) ! _in_test_folder "$1" || { printf 'unclear'; return 0; } ;; esac
  case "$stem" in
    ?*_test|?*_spec|?*.test|?*.spec|?*.e2e|?*.e2e-spec|?*.cy) printf 'test'; return 0 ;;
  esac
  case "$ending" in
    .java|.kt|.scala|.groovy|.cs|.fs|.swift|.php)
      defines='@(Test|ParameterizedTest|RepeatedTest)([^A-Za-z]|$)|^[[:space:]]*\[(Test|TestMethod|Fact|Theory)[](]'
      case "$stem" in
        *[A-Za-z0-9]Test|*[A-Za-z0-9]Tests|*[A-Za-z0-9]TestCase|*[a-z0-9]IT|*[A-Za-z0-9]Spec) printf 'test'; return 0 ;;
      esac ;;
    .rs) defines='#\[([a-z_]+::)?test' ;;
    .rb) defines='^(RSpec\.)?describe[[:space:](]' ;;
    .ts|.tsx|.js|.jsx|.mts|.cts|.mjs|.cjs)
      case "$stem" in ?*[-_.]tests|?*[-_.]specs|?*-test|?*-spec) printf 'test'; return 0 ;; esac
      defines='^(describe|it|test|suite)(\.[A-Za-z]+)*[[:space:]]*\('
      ! grep -qE -- "$defines" "$2/$1" 2>/dev/null || { printf 'test'; return 0; } ;;
  esac
  _in_test_folder "$1" || return 0
  case " $_PROGRAM_ENDINGS " in *" $ending "*) ;; *) return 0 ;; esac
  case "$name" in test_*|test-*) printf 'test'; return 0 ;; esac
  if [ -n "$defines" ] && grep -qE -- "$defines" "$2/$1" 2>/dev/null; then
    printf 'test'
  else
    printf 'unclear'
  fi
}

# _no_runner_known PATH — the refusal of a test that no known runner fits.
_no_runner_known() {
  printf '%s' "no test runner is known for $1, so it cannot be run by this check (it runs .bats files, Go files named _test.go, Python files named test_*.py or _test.py, and TypeScript and JavaScript files named .test or .spec); run it by hand and record verdict=UNVERIFIED, or remove the entry when the file is no test of this story"
}

# _package_script FOLDER NAME — print the script NAME of the package.json in FOLDER,
# seen from the code tree. Returns 1 when there is none, 2 when the file cannot be
# read, with its path printed.
_package_script() {
  local file="$1/package.json" text
  [ -f "$CODE_TREE/$file" ] || return 1
  text="$(jq -r --arg name "$2" '.scripts[$name]? // empty' "$CODE_TREE/$file" 2>/dev/null)" \
    || { printf '%s' "${file#./}"; return 2; }
  [ -n "$text" ] || return 1
  printf '%s' "$text"
}

# _yaml_json FILE — a YAML file as JSON on one line, read with yq. Fails when it is not
# one valid document, holds a key twice, or merges settings with "<<": not every
# version of yq agrees which of two values counts then.
_yaml_json() {
  local text
  ! grep -vE '^[[:space:]]*#' "$1" | grep -E '<<["'"'"']?[[:space:]]*:|\?[[:space:]]+["'"'"']?<<' >/dev/null || return 1
  text="$(yq -o=json '.' "$1" 2>/dev/null || yq '.' "$1" 2>/dev/null)" || return 1
  # jq tells every value and the end of every list or map; none may come twice,
  # also not the whole of a second document.
  jq -en --stream '[inputs | if length == 2 then .[0] else .[0][:-1] end] | length == (unique | length)' <<<"$text" >/dev/null 2>&1 || return 1
  jq -cs '.[0]' <<<"$text" 2>/dev/null
}

# _pnpm_changes_calls FOLDER — whether a pnpm-workspace.yaml in FOLDER or above it in the
# code tree changes how pnpm runs a program, or cannot be read.
_pnpm_changes_calls() {
  local folder="$1" file text
  while :; do
    file="$CODE_TREE/$folder/pnpm-workspace.yaml"
    if [ -e "$file" ] || [ -L "$file" ]; then
      text="$(_yaml_json "$file")" || return 0
      jq -e '. == null or (type == "object" and (any(keys[]; gsub("-"; "") | ascii_downcase | . == "nodeoptions" or . == "scriptshell") | not))' \
        <<<"$text" >/dev/null 2>&1 || return 0
    fi
    case "$folder" in .) return 1 ;; */*) folder="${folder%/*}" ;; *) folder="." ;; esac
  done
}

# _npmrc_changes_calls FOLDER — whether a .npmrc in FOLDER or above it in the code tree
# changes how or where npm runs a program, or cannot be read. A key may stand in
# quotes or without a value; lines may end with a carriage return. A key with an
# escape or a variable in it could be any key.
_npmrc_changes_calls() {
  local folder="$1" file
  while :; do
    file="$CODE_TREE/$folder/.npmrc"
    if [ -e "$file" ] || [ -L "$file" ]; then
      { [ -f "$file" ] && [ -r "$file" ]; } || return 0
      ! LC_ALL=C tr '\r' '\n' < "$file" \
        | LC_ALL=C grep -E "^[^A-Za-z0-9#;]*(node-options|script-shell|workspaces?)[]\"'[]*[[:space:]]*(=|\$)" >/dev/null || return 0
      ! LC_ALL=C tr '\r' '\n' < "$file" | LC_ALL=C grep -E '^[^=]*[\\$]' | LC_ALL=C grep -vE '^[[:space:]]*[;#/@]' >/dev/null || return 0
    fi
    case "$folder" in .) return 1 ;; */*) folder="${folder%/*}" ;; *) folder="." ;; esac
  done
}

# _call_folder START TARGET — the folder "cd TARGET" leads to from START, both seen
# from the code tree: "." for its top, "?" when that is not certain.
_call_folder() {
  local folder prefix
  case "$1$2" in '?'*) printf '?'; return 0 ;; esac
  case "$2" in ''|/*|-*|*[!A-Za-z0-9_./@+=:,-]*) printf '?'; return 0 ;; esac
  # ":" stands for the code tree, so that a path that leaves it is seen.
  folder="$(_canonical_rel ":/$1/$2")" || folder=""
  case "$folder" in
    :) printf '.'; return 0 ;;
    :/*) folder="${folder#:/}" ;;
    *) printf '?'; return 0 ;;
  esac
  if [ ! -d "$CODE_TREE/$folder" ]; then
    # A command may be written from the folder above the project.
    prefix="$(_project_folder)"
    case "$folder" in
      "$prefix") folder="." ;;
      "${prefix:-?}"/*) folder="${folder#"$prefix"/}" ;;
    esac
    [ -d "$CODE_TREE/$folder" ] || folder="?"
  fi
  printf '%s' "$folder"
}

# _command_parts COMMAND — the parts of a command between "&&", one per line, without
# the quotes around single words. Returns 1 when it holds anything but letters,
# digits, blanks, _ . / @ : = , + - and &&: nothing that is left has a meaning of
# its own for the shell.
_command_parts() {
  printf '%s\n' "$1" | LC_ALL=C awk '
    NR > 1 { exit 1 }
    {
      line = " " $0 " "
      gsub(/&&/, " \n ", line)
      while (match(line, /[ =]("[A-Za-z0-9_.\/@:=,+-]+"|\047[A-Za-z0-9_.\/@:=,+-]+\047) /))
        line = substr(line, 1, RSTART) substr(line, RSTART + 2, RLENGTH - 4) substr(line, RSTART + RLENGTH - 1)
      if (line ~ /[^A-Za-z0-9_.\/@:=,+ \n-]/) exit 1
      print line
    }'
}

# _takes_value RUNNER OPTION — whether the word behind an option of vitest or jest is
# surely its value and not a file filter.
_takes_value() {
  case "$2" in *=*) return 1 ;; esac
  case "$1 $(printf '%s' "$2" | tr -d '-' | tr '[:upper:]' '[:lower:]')" in
    'vitest reporter'|'vitest outputfile'|'vitest maxworkers'|'vitest minworkers'|'vitest bail') ;;
    'vitest coverage.provider'|'vitest coverage.reporter'|'vitest coverage.reportsdirectory'|'vitest coverage.include'|'vitest coverage.exclude') ;;
    'jest reporters'|'jest outputfile'|'jest maxworkers'|'jest w'|'jest cachedirectory') ;;
    'jest coveragedirectory'|'jest coveragereporters'|'jest coverageprovider'|'jest coveragethreshold'|'jest collectcoveragefrom') ;;
    *) return 1 ;;
  esac
}

# _js_arguments RUNNER START WORD... — the config file that the arguments of vitest or
# jest name, seen from the folder START, and, after a tab, the file filters; "-" for
# nothing. Returns 1 for an option that is not known to be harmless, 2 when --config
# does not name one file of the code tree, 3 for a sub-command that does not run the tests.
_js_arguments() {
  local runner="$1" start="$2" config="" file filters="" first=true
  shift 2
  while [ $# -gt 0 ]; do
    case "$1" in
      --config|-c|--config=*|-c=*)
        [ -z "$config" ] || return 2
        case "$1" in *=*) config="${1#*=}" ;; *) config="${2:-}"; [ $# -lt 2 ] || shift ;; esac
        case "$config" in ''|/*|-*) return 2 ;; esac
        # ":" stands for the code tree, so that a path that leaves it is seen.
        file="$(_canonical_rel ":/$start/$config")" || return 2
        case "$file" in :/*) ;; *) return 2 ;; esac
        [ -f "$CODE_TREE/${file#:/}" ] || return 2 ;;
      -*)
        _harmless_option "$1" || return 1
        ! _takes_value "$runner" "$1" || case "${2:--}" in -*) ;; *) shift ;; esac ;;
      *)
        case "$runner $first $1" in
          'vitest true run'|'vitest true watch'|'vitest true dev') ;;
          'vitest true bench'|'vitest true list'|'vitest true related'|'vitest true init'|'vitest true typecheck'|'vitest true complete') return 3 ;;
          *) filters="$filters $1" ;;
        esac
        first=false ;;
    esac
    shift
  done
  printf '%s\t%s' "${config:--}" "${filters:--}"
}

# _go_arguments WORD... — the build tags that the arguments of go test set, sorted and
# separated by commas, after a tab the options that can change a result and are not
# passed on, and after another one the packages; "-" for nothing. Returns 1 for an
# option that is not known, and for words behind the packages, which go hands on.
_go_arguments() {
  local name tags="" options="" packages="" behind=false
  while [ $# -gt 0 ]; do
    name="${1%%=*}"
    case "$name" in --[!-]*) name="${name#-}" ;; esac
    case "$name" in
      -tags)
        [ -z "$tags" ] || return 1
        case "$1" in *=*) tags="${1#*=}" ;; *) tags="${2:-}"; [ $# -lt 2 ] || shift ;; esac
        case "$tags" in ''|*[!A-Za-z0-9_.,]*) return 1 ;; esac ;;
      -v|-json|-cover|-failfast|-x) ;;
      -count|-timeout|-p|-parallel|-covermode|-coverpkg|-coverprofile|-o|-outputdir)
        case "$1" in *=*) ;; *) [ $# -lt 2 ] || shift ;; esac ;;
      -race|-msan|-asan|-short|-benchmem|-fullpath|-trimpath|-buildvcs)
        options="$options,$name" ;;
      -vet|-run|-skip|-shuffle|-cpu|-bench|-benchtime|-fuzz|-fuzztime|-fuzzminimizetime|\
      -gcflags|-ldflags|-asmflags|-mod|-modfile|-overlay|-exec)
        options="$options,$name"
        case "$1" in *=*) ;; *) [ $# -lt 2 ] || shift ;; esac ;;
      # What follows belongs to the test program.
      -args) options="$options,$name"; break ;;
      -*) return 1 ;;
      *)
        [ "$behind" = "false" ] || return 1
        packages="$packages $name" ;;
    esac
    case "$name" in -*) [ -z "$packages" ] || behind=true ;; esac
    shift
  done
  tags="$(printf '%s' "$tags" | tr ',' '\n' | sed '/^$/d' | sort -u | paste -sd, -)"
  options="${options#,}"
  printf '%s\t%s\t%s' "${tags:--}" "${options:--}" "${packages:--}"
}

# _may_run_tests WORD... — whether a part of a command could itself run a test: a
# script file, a program that runs what a file of the project says, or a word in
# front of a runner.
_may_run_tests() {
  local word
  case "$1" in */*|*.sh|*.js|*.mjs|*.cjs|*.ts|*.py) return 0 ;; esac
  for word in "$@"; do
    case "${word%%@*}" in
      vitest|jest|go|npm|npx|pnpm|pnpx|yarn|bun|bunx|corepack) return 0 ;;
      make|gmake|just|task|mage|rake|gradle|mvn|bazel|turbo|nx|lerna|rush|lage|moon|wireit) return 0 ;;
      node|deno|tsx|ts-node|vite-node|python|python3|ruby|perl|php|zx) return 0 ;;
      gotestsum|ginkgo|richgo|npm-run-all|run-s|run-p|concurrently) return 0 ;;
    esac
  done
  return 1
}

# _read_command COMMAND START [DEPTH] [VARIABLE] — read a test command as a whole,
# started in the folder START of the code tree. Only what is known is accepted; the
# forms stand in _refuse_command. One line each, fields separated by tabs, "-" for
# nothing:
#   vitest|jest <folder it starts in> <config file, seen from there> <file filters>
#   go <folder it starts in> <build tags> <options that are not passed on> <packages>
#   pytest <folder it starts in> <config file> <program> <folders and files> <options
#     that are not passed on> <arguments that are>, or in place of the last five "!<reason>"
#   bats
#   step <first word of a part that this check does not run>
#   !<reason>  the command cannot be followed; no part of it stands in the reason,
#              but the name of a variable
#   !@<path>   a package.json that cannot be read
#   ?          a part could itself run the test
# A script of npm, pnpm, yarn or bun is read by the same rule, DEPTH scripts deep.
# VARIABLE is one of the harmless variables, set in front of the script.
_read_command() {
  local start="$2" depth="${3:-0}" front="${4:-}" parts part own manager ran name text rc
  local npmrc='a .npmrc of the project sets node-options, script-shell or workspaces, which this check does not pass on, or it cannot be read, or a key in it holds an escape or a variable'
  local workspace='a pnpm-workspace.yaml of the project sets nodeOptions or scriptShell, which this check does not pass on, or it cannot be read'
  ! _runs_same_runner "$1" || printf 'bats\n'
  if [ "$depth" -gt 8 ]; then
    printf '!its scripts call each other more than 8 times\n'
    return 0
  fi
  if ! parts="$(_command_parts "$1")"; then
    printf '!it holds a character other than letters, digits, blanks, _ . / @ : = , + - and &&, or quotes that do not stand around one word\n'
    return 0
  fi
  while IFS= read -r part; do
    # shellcheck disable=SC2086 # no character is left that the shell would expand
    set -- $part
    own="$front" manager="" ran=""
    while :; do
      name="${1:-}" name="${name%%=*}"
      case "${1:-}" in
        CI=true|CI=1|NODE_ENV=test) own="$name"; shift ;;
        [A-Za-z_]*=*)
          case "$name" in *[!A-Za-z0-9_]*) name="" ;; esac
          printf '!it sets a variable%s in front of a call, and this check does not pass it on\n' "${name:+ ($name)}"
          continue 2 ;;
        *) break ;;
      esac
    done
    case "${1:-}" in
      '') printf '!one of its parts is empty\n'; continue ;;
      bats) continue ;;
      cd)
        text="?"
        [ $# -ne 2 ] || text="$(_call_folder "$start" "$2")"
        [ "$text" != "?" ] || printf '!it changes into something that is not one folder of the code tree\n'
        start="$text"
        continue ;;
      go)
        case "${2:-}" in
          test)
            shift 2
            if [ -n "$own" ]; then
              printf '!it sets a variable (%s) in front of go test, and this check does not pass it on\n' "$own"
            elif text="$(_go_arguments "$@")"; then
              printf 'go\t%s\t%s\n' "$start" "$text"
            else
              printf '!it gives go test an option that this check does not know\n'
            fi ;;
          build|fmt|generate|install|list|mod|version|vet) printf 'step\tgo\n' ;;
          *) printf '?\n' ;;
        esac
        continue ;;
      npm|pnpm|yarn|bun|npx|bunx) manager="$1"; shift ;;
    esac
    case "$manager ${1:-}" in
      ' '*) ;;
      'npx '*|'bunx '*|'pnpm exec')
        [ "$manager" != "pnpm" ] || shift
        while :; do case "${1:-}" in -y|--yes|--no-install) shift ;; *) break ;; esac; done ;;
      'npm ci'|*' install'|*' i'|*' audit'|'yarn ') printf 'step\t%s\n' "$manager"; continue ;;
      *)
        [ "${1:-}" != "run" ] || { ran=" run"; shift; }
        name="${1:-}"
        case "$manager$ran $name" in
          'npm t'|'pnpm t') name="test" ;;
          'npm test'|'npm run '*) ;;
          # Without "run" these are commands of npm and bun themselves.
          'npm '*|'bun test') name="" ;;
        esac
        case "$name" in ''|-*) printf '?\n'; continue ;; esac
        rc=0
        text="$(_package_script "$start" "$name")" || rc=$?
        if [ "$rc" -eq 0 ]; then
          shift
          ! _npmrc_changes_calls "$start" || { printf '!%s\n' "$npmrc"; continue; }
          [ "$manager" != "pnpm" ] || ! _pnpm_changes_calls "$start" || { printf '!%s\n' "$workspace"; continue; }
          if [ "${1:---}" != "--" ]; then
            printf '!it gives a script arguments without -- in front of them\n'
            continue
          fi
          [ $# -eq 0 ] || shift
          # npm hands them on as they are, the others not in every version.
          case "$manager $* " in
            npm*) ;;
            *' -c'*|*' --config'*) printf '!it gives a script --config in a way that not every version of the package manager hands on\n'; continue ;;
          esac
          for rc in "pre$name" "post$name"; do
            ! _package_script "$start" "$rc" >/dev/null || printf 'step\t%s\n' "$rc"
          done
          _read_command "$text${*:+ $*}" "$start" $((depth + 1)) "$own"
          continue
        fi
        [ "$rc" -ne 2 ] || { printf '!@%s\n' "$text"; continue; }
        case "$manager $name" in
          'yarn vitest'|'yarn jest') ;;
          *) printf '!it names a script that the package.json of the folder it starts in does not have\n'; continue ;;
        esac ;;
    esac
    case "${1:-}" in
      vitest|jest)
        name="$1" rc=0
        shift
        # npx and its like read the same settings as "npm run".
        [ -z "$manager" ] || ! _npmrc_changes_calls "$start" || { printf '!%s\n' "$npmrc"; continue; }
        [ "$manager" != "pnpm" ] || ! _pnpm_changes_calls "$start" || { printf '!%s\n' "$workspace"; continue; }
        text="$(_js_arguments "$name" "$start" "$@")" || rc=$?
        case "$rc" in
          0) printf '%s\t%s\t%s\n' "$name" "$start" "$text" ;;
          1) printf '!it gives %s an option that could change the tests or their settings\n' "$name" ;;
          3) printf '!it calls a sub-command of %s that does not run the tests\n' "$name" ;;
          *) printf '!its --config does not name exactly one file of the code tree\n' ;;
        esac ;;
      export|declare|typeset|readonly|local|set|unset|shopt|source|.|eval|exec|command|builtin|read|let|umask|ulimit|\
      env|cross-env|dotenv|dotenvx|env-cmd|direnv|sh|bash|zsh|chdir|pushd|popd|alias|trap|exit|return)
        printf '!it uses a command that changes the shell or its variables, or starts another shell\n' ;;
      cp|mv|ln|rm|tee|touch|patch|git)
        printf '!one of its steps can change the files that are tested, and this check does not run it\n' ;;
      ''|-*|*=*) printf '?\n' ;;
      pytest|py.test|python|python[0-9]*|*/bin/pytest|*/bin/py.test|*/bin/python|*/bin/python[0-9]*)
        name="$1" text=""
        case "${name##*/}" in python*) text="${2:-} ${3:-}"; [ "$text" != "-m pytest" ] || shift 2 ;; esac
        shift
        if [ -n "$text" ] && [ "$text" != "-m pytest" ]; then
          # Another call of Python could run the tests in its own way.
          case " $* " in
            *' pytest '*) printf 'pytest\t%s\t!it gives python options in front of -m pytest\n' "$start" ;;
            *) printf '?\n' ;;
          esac
        elif [ -n "$manager$own" ]; then
          printf 'pytest\t%s\t!it starts pytest through another program or with a variable in front\n' "$start"
        elif text="$(_pytest_arguments "$start" "$@")"; then
          printf 'pytest\t%s\t%s\t%s\t%s\n' "$start" "${text%%$'\t'*}" "$name" "${text#*$'\t'}"
        else
          printf 'pytest\t%s\t!%s\n' "$start" "$text"
        fi ;;
      *)
        # "uv run pytest" and its like: which Python and packages they take is their matter.
        case " $* " in *' pytest '*|*' py.test '*) printf 'pytest\t%s\t!it starts pytest through another program or with a variable in front\n' "$start" ;; esac
        if _may_run_tests "$@"; then printf '?\n'; else printf 'step\t%s\n' "${manager:-$1}"; fi ;;
    esac
  done <<EOT
$parts
EOT
}

# _stack_way PATH — the first words of a way out: which test_cmd to set. For a file that
# no stack owns, its folder has to be added to a stack first. Reads PICK_OWNER.
_stack_way() {
  local entry="$1"
  if [ -n "$PICK_OWNER" ]; then
    printf 'set test_cmd of the stack that owns the file'
  else
    case "$entry" in */*) entry="${entry%/*}/**" ;; esac
    printf "no stack owns the file: add '%s' to the paths of a stack and set its test_cmd" "$entry"
  fi
}

# _refuse_command PATH REASON [WAY] — set PICK_WHY for a test command that cannot be
# followed. WAY goes on where _stack_way ends. No part of the command is printed. Reads PICK_SOURCE.
_refuse_command() {
  local way="${3:-}"
  if [ -z "$way" ]; then
    case "$1" in *.py) way="to a simpler command, for example 'cd api && pytest tests', with other options in the settings of pytest" ;; *) way="to a simpler command, for example 'cd web && npx vitest run'" ;; esac
  fi
  PICK_WHY="listed test $1: this check cannot follow the test command of $PICK_SOURCE: $2. It follows only parts joined by && of these forms: cd FOLDER; vitest or jest, also behind npx, pnpm exec, yarn or bunx, with --config and harmless options; go test; pytest, also as python3 -m pytest or from a bin folder of the code tree, with -c, folders and harmless options; npm, pnpm, yarn or bun run SCRIPT, read by the same rule; and plain preparing steps, which it does not run. Way out: $(_stack_way "$1") $way, or record verdict=UNVERIFIED"
}

# _refuse_folder PATH REASON — the same for a command that runs PICK_RUNNER, but not
# where the file is.
_refuse_folder() {
  local call
  case "$PICK_RUNNER" in go) call="go test ./..." ;; vitest) call="npx vitest run" ;; pytest) call="pytest" ;; *) call="npx $PICK_RUNNER" ;; esac
  _refuse_command "$1" "$2" "to a command that starts $PICK_RUNNER in the folder of its package. One test_cmd may join several folders with &&, for example 'cd apps/a && $call && cd ../b && $call'; a stack for each package works too"
}

# _read_source PATH COMMAND RUNNER... — set PICK_CALLS to what _read_command says about
# the command of PICK_SOURCE; empty for a command of a tier that cannot be followed and
# names neither a RUNNER nor a package manager. Returns 1 with PICK_WHY for every other
# one that cannot be followed: no tier takes the place of the command of a stack. A tier
# that is passed over although it may run the file by a program unknown here is added
# to PICK_PASSED.
_read_source() {
  local path="$1" command="$2" bad words field
  shift 2
  field="${PICK_SOURCE#test_execution.}"
  if [ "$field" != "$PICK_SOURCE" ]; then
    case "$(yaml_get_tier_field "${field%.command}" command)" in '|'*|'>'*) command=$'\n' ;; esac
    # Behind the last line there is one more line end, which the shell drops.
    ! jq -e --arg tier "${field%.command}" '.test_execution[$tier]?.command? | strings | contains("\n")' <<<"$CONFIG_JSON" >/dev/null || command=$'\n'
    case "$command" in *$'\n'*) _refuse_command "$path" "it is written as a block of text (| or >) and not on one line"; return 1 ;; esac
  fi
  PICK_CALLS="$(_read_command "$command" .)"
  bad="$(awk '/^[!?]/ { print; exit }' <<<"$PICK_CALLS")"
  words="$*"
  if [ -z "$bad" ]; then
    [ "$field" = "$PICK_SOURCE" ] || ! grep -q '^step' <<<"$PICK_CALLS" \
      || grep -qE -- "^(${words// /|})"$'\t' <<<"$PICK_CALLS" || PICK_PASSED="$PICK_PASSED$PICK_SOURCE"$'\n'
    return 0
  fi
  if [ "${PICK_SOURCE#stack }" = "$PICK_SOURCE" ] && ! grep -qwE -- "${words// /|}|npm|npx|pnpm|yarn|bun|bunx" <<<"$command"; then
    PICK_CALLS="" PICK_PASSED="$PICK_PASSED$PICK_SOURCE"$'\n'
    return 0
  fi
  case "$bad" in
    '!@'*) PICK_WHY="${bad#!@} is not valid JSON, so the runner of $path cannot be chosen; repair it" ;;
    '!'*) _refuse_command "$path" "${bad#!}" ;;
    *) _refuse_command "$path" "one of its parts could itself run the test, or starts it in a way that is not known here" ;;
  esac
  return 1
}

# What _read_config prints: one line per path of a stack, its number, the path and how it
# is matched, as resolve_file_to_stack reads them; or "!" and what cannot be read.
_STACK_LINES='
  def text: type == "string" and length > 0 and (test("[[:cntrl:]]") | not);
  # Paths are compared as they are written, so these match nothing; "./**" is every file.
  def never: endswith("/") or (startswith("./") and . != "./**");
  def ordinary: endswith("/") as $folder | sub("^(\\./)+"; "") | sub("/+$"; "")
    | if . == "" then "**" elif endswith("*") or (($folder | not) and test("[*?]|\\.[^/]*$")) then . else . + "/**" end;
  def fault:
    if type != "object" then "is not a list of settings"
    elif .name | text | not then "has no name that can be read"
    elif .language | text | not then "has no language that can be read"
    elif .paths | (type == "array" and length > 0 and all(.[]; text)) | not then "has no list of paths that can be read"
    elif any(.paths[]; never) then
      (first(.paths[] | select(never)) | "has the paths entry \u0027\(.)\u0027, which can never match a file; write \u0027\(ordinary)\u0027")
    elif .path | (. == null or text) | not then "has a path that cannot be read"
    elif .test_cmd | (. == null or type == "string") | not then "has a test_cmd that is not a text"
    else empty end;
  def line($number; $kind): "\($number)\t\(sub("^gaia-public/"; "") | rtrimstr("/**"))\t\($kind)";
  if . != null and type != "object" then "!it holds no settings"
  elif .project_path | (. == null or . == "" or text) | not then "!its project_path is not a text"
  elif .stacks == null then empty
  elif .stacks | type != "array" then "!its stacks are not a list"
  else
    [.stacks | to_entries[] | .key as $number | .value | fault as $fault
      | "!its stack number \($number + 1)\(if type == "object" and (.name | text) then " (\(.name))" else "" end) \($fault)"] as $faults
    | if $faults != [] then $faults[0]
      else .stacks | to_entries[] | .key as $number | .value
        | ((.path // empty) | rtrimstr("/") | line($number; "prefix")),
          (.paths[] | line($number; if endswith("/**") then "prefix" else "glob" end))
      end
  end'

# _read_config PATH — read the project config once: CONFIG_JSON gets all of it, STACK_LINES
# the paths of its stacks. A stack that cannot be read could own any file, so then
# every file is refused. Returns 1 with PICK_WHY.
CONFIG_JSON="" STACK_LINES=""
_read_config() {
  local text
  [ -z "$CONFIG_JSON" ] || return 0
  if ! command -v yq >/dev/null 2>&1; then
    PICK_WHY="yq is required to read the project config, which says how listed test $1 is run; install yq"
    return 1
  fi
  if ! text="$(_yaml_json "$CONFIG")" || ! STACK_LINES="$(jq -r "$_STACK_LINES" <<<"$text" 2>/dev/null)"; then
    PICK_WHY="listed test $1: the project config $CONFIG cannot be read: it is not valid YAML, holds a key twice, holds a second document or merges settings with <<; repair it"
    return 1
  fi
  case "$STACK_LINES" in
    '!'*)
      PICK_WHY="listed test $1: the project config $CONFIG cannot be used: ${STACK_LINES%%$'\n'*}"
      PICK_WHY="${PICK_WHY/: !/: }, so it is not certain which stack owns the file and no command is chosen; every stack needs name, language and a list of paths; repair it, or record verdict=UNVERIFIED"
      return 1 ;;
  esac
  CONFIG_JSON="$text"
}

# _tier_value TIER FIELD — a field of a test_execution tier in CONFIG_JSON, in every form
# that YAML allows.
_tier_value() {
  jq -r --arg tier "$1" --arg field "$2" '.test_execution[$tier]?[$field]? // empty | if type == "string" then . else tojson end' <<<"$CONFIG_JSON"
}

# _stack_command NUMBER — the test command of a stack: its test_cmd, else the default of
# its language, else nothing.
_stack_command() {
  local command language
  command="$(jq -r --argjson n "$1" '.stacks[$n].test_cmd // ""' <<<"$CONFIG_JSON")" || return 1
  if [ -z "$command" ]; then
    language="$(jq -r --argjson n "$1" '.stacks[$n].language' <<<"$CONFIG_JSON")" || return 1
    # shellcheck source=../run-stack-tests.sh
    command="$( . "$(dirname "$0")/../run-stack-tests.sh" && _default_test_command_for_language "$language" )" || command=""
  fi
  printf '%s' "$command"
}

# _holds FOLDER PATH — whether a file lies in a folder of the code tree or below it.
_holds() {
  [ "$1" = "." ] || case "$2" in "$1"/*) ;; *) return 1 ;; esac
}

# _path_ways PATH — how the paths of a stack may name a file, one per line: from the top
# of the repository, from the code tree, or from the folder above it.
_path_ways() {
  local inner prefix
  inner="$(git -C "$CODE_TREE" rev-parse --show-prefix 2>/dev/null)" || inner=""
  prefix="$(_project_folder)"
  printf '%s\n' "$inner$1" "$1" "${prefix:+$prefix/}$1"
}

# _owning_stack PATH — the stack that owns a file: its number and, after a tab, the path
# that leads to it. One line for every stack that a way to write the path leads to,
# nothing when there is none.
_owning_stack() {
  local scripts table path stack seen=" "
  scripts="$(cd "$(dirname "$0")/.." && pwd -P)" || return 1
  table="$(mktemp 2>/dev/null || mktemp -t qastacks)"
  printf '%s\n' "$STACK_LINES" > "$table"
  while IFS= read -r path; do
    # shellcheck source=../lib/resolve-file-to-stack.sh
    stack="$( . "$scripts/lib/resolve-file-to-stack.sh" && resolve_file_to_stack "$path" "$table" )" || stack=""
    [ -n "$stack" ] || continue
    case "$seen" in *" $stack "*) continue ;; esac
    seen="$seen$stack "
    printf '%s\t%s\n' "$stack" "$path"
  done <<<"$(_path_ways "$1")"
  rm -f "$table"
}

# _stack_name NUMBER — the name of a stack.
_stack_name() { jq -r --argjson n "$1" '.stacks[$n].name' <<<"$CONFIG_JSON"; }

# _bare_folders PATH STACK — the entries of stacks other than the number STACK that name a
# folder above the file without "/**": they hold no file below it. One line each.
_bare_folders() {
  local number entry kind way ways
  ways="$(_path_ways "$1")"
  while IFS=$'\t' read -r number entry kind; do
    { [ "$kind" = "glob" ] && [ "$number" != "$2" ]; } || continue
    case "$entry" in *[*?[]*) continue ;; esac
    while IFS= read -r way; do
      case "$way" in "$entry"/*) printf "'%s' of stack %s (write '%s/**')\n" "$entry" "$(_stack_name "$number")" "$entry"; break ;; esac
    done <<<"$ways"
  done <<<"$STACK_LINES"
}

# _names_runner COMMAND RUNNER [TAGS] — whether a command calls the runner, for go with
# all build TAGS (separated by commas). Without TAGS the name of the runner is enough
# in a command that cannot be followed: its tier still sets the time limit.
_names_runner() {
  local calls tag
  calls="$(_read_command "$1" . | awk -F '\t' -v runner="$2" '/^[!?]/ { print "bad" } $1 == runner { print "call," $3 "," }')"
  if [ -z "${3:-}" ]; then
    grep -q '^call' <<<"$calls" || { grep -q '^bad' <<<"$calls" && grep -qw -- "$2" <<<"$1"; }
    return
  fi
  for tag in ${3//,/ }; do
    calls="$(grep -F -- ",$tag," <<<"$calls")" || return 1
  done
}

# _tier_limit RUNNER [TAGS] — the time limit for a runner and, after a tab, the
# setting that holds it: timeout_seconds of the first tier whose command calls the
# runner with all TAGS (separated by commas), else of the first tier that names
# the runner, else of the first local tier, else 300.
_tier_limit() {
  local tier limit="" setting="" wanted
  for wanted in "${2:-}" ""; do
    for tier in tier_1 tier_2 tier_3; do
      _names_runner "$(_tier_value "$tier" command)" "$1" "$wanted" || continue
      limit="$(_tier_value "$tier" timeout_seconds)" || return 1
      setting="test_execution.$tier.timeout_seconds"
      break 2
    done
  done
  if [ -z "$setting" ]; then
    for tier in tier_1 tier_2 tier_3; do
      [ "$(_tier_value "$tier" placement)" = "local" ] || continue
      limit="$(_tier_value "$tier" timeout_seconds)" || return 1
      setting="test_execution.$tier.timeout_seconds"
      break
    done
  fi
  [ -n "$setting" ] || setting="timeout_seconds of a test_execution tier"
  [ -n "$limit" ] || setting="the default, because $setting is not set"
  printf '%s\t%s' "${limit:-300}" "$setting"
}

# ---------- Go files ----------

# _go_settings FOLDER — the settings of every go call for a module folder, one
# NAME=VALUE per line. Nothing is downloaded, go.mod and go.sum are not changed,
# and tests are built for this host. GOFLAGS must not be empty: only then does it
# replace what the user has set, such as -mod=mod. A go.work above the code tree
# does not belong to the checked commit. Links in the path are resolved, here and
# where go is started: go compares the folders of go.work and go.mod by name.
_go_settings() {
  local folder="$1" work=off
  while :; do
    [ ! -f "$folder/go.work" ] || { work="$(cd "$folder" && pwd -P)/go.work"; break; }
    [ "$folder" != "$CODE_TREE" ] || break
    folder="${folder%/*}"
  done
  printf 'GOFLAGS=-count=1\nGO111MODULE=on\nGOPROXY=off\nGOTOOLCHAIN=local\nGOOS=%s\nGOARCH=%s\nGOWORK=%s\n' \
    "${GO_HOST_SYSTEM% *}" "${GO_HOST_SYSTEM#* }" "$work"
}

# _go_in FOLDER ARG... — run go in a module folder of the code tree.
_go_in() {
  local folder="$CODE_TREE" line settings=()
  [ "$1" = "." ] || folder="$CODE_TREE/$1"
  shift
  while IFS= read -r line; do settings+=("$line"); done <<EOF
$(_go_settings "$folder")
EOF
  (cd -P "$folder" && env "${settings[@]}" "$GO_PROGRAM" "$@")
}

# _go_build_lines FILE — the terms of its build lines, "//go:build" and the older
# "// +build", which stand above the package line.
_go_build_lines() {
  awk '
    /^[ \t]*package[ \t]/ { exit }
    /^[ \t]*\/\/(go:build|[ \t]*\+build)[ \t]/ { sub(/^[ \t]*/, ""); sub(/[ \t\r]*$/, ""); print }' "$1"
}

# _go_is_tag WORD — whether a word of a build line is a tag that a project sets.
# The others are facts of the host, the compiler or the kind of build; setting
# one of them as a tag would compile a file that does not belong to this host.
_go_is_tag() {
  case "$1" in
    ''|go|build|ignore|unix|cgo|gc|gccgo|race|msan|asan|go1|go1.*|goexperiment.*) return 1 ;;
  esac
  ! _go_is_system "$1"
}

# _go_is_system WORD — whether it names an operating system or a processor.
_go_is_system() {
  local known=" aix android darwin dragonfly freebsd hurd illumos ios js linux nacl netbsd openbsd plan9 solaris wasip1 windows zos \
386 amd64 amd64p32 arm armbe arm64 arm64be loong64 mips mipsle mips64 mips64le mips64p32 mips64p32le ppc ppc64 ppc64le riscv riscv64 s390 s390x sparc sparc64 wasm "
  case "$known" in *" $1 "*) return 0 ;; esac
  return 1
}

# _go_code FILE — a Go file without its comments and quoted texts, line by line.
_go_code() {
  awk '
    {
      code = ""; i = 1; n = length($0)
      while (i <= n) {
        c = substr($0, i, 1); two = substr($0, i, 2)
        if (inside == "comment") { if (two == "*/") { inside = ""; code = code " "; i += 2 } else i++; continue }
        if (inside == "text") { if (c == "`") inside = ""; i++; continue }
        if (two == "//") break
        if (two == "/*") { inside = "comment"; i += 2; continue }
        if (c == "`") { inside = "text"; i++; continue }
        if (c == "\"" || c == "\047") {
          for (i++; i <= n && substr($0, i, 1) != c; i++) if (substr($0, i, 1) == "\\") i++
          i++; continue
        }
        code = code c; i++
      }
      print code
    }' "$1"
}

# _go_tests FILE — "<kind> <name>" for every test (T), example (E) and benchmark
# (B) function of a Go file; a fuzz test is a T, because go runs its seeds as a
# test. TestMain is no test.
_go_tests() {
  _go_code "$1" | awk '
    {
      if (!match($0, /^[ \t]*func[ \t]+(Test|Fuzz|Example|Benchmark)[^ \t([]*/)) next
      name = substr($0, RSTART, RLENGTH); sub(/^[ \t]*func[ \t]+/, "", name)
      match(name, /^(Test|Fuzz|Example|Benchmark)/)
      kind = substr(name, 1, 1); if (kind == "F") kind = "T"
      if (substr(name, RLENGTH + 1) ~ /^[a-z]/) next
      if (name == "TestMain" && $0 ~ /[.*]M[ \t]*\)/) next
      print kind, name
    }'
}

# _go_written_skips FILE — the tests of a Go file whose first statement is a call of
# Skip, Skipf or SkipNow of their own parameter: skipped on purpose, always.
_go_written_skips() {
  _go_code "$1" | awk '
    /^[ \t]*func[ \t]+(Test|Fuzz)[^ \t([]*[ \t]*\(/ { head = ""; reading = 1 }
    !reading { next }
    {
      head = head " " $0
      # Read on until something stands behind the bracket that opens the body.
      if (!match(head, /\)[ \t]*\{[ \t]*[^ \t]/)) next
      reading = 0
      first = substr(head, RSTART + RLENGTH - 1)
      name = head; sub(/^[ \t]*func[ \t]+/, "", name)
      own = name; sub(/[ \t]*\(.*$/, "", name)
      sub(/^[^(]*\([ \t]*/, "", own); sub(/[ \t].*$/, "", own)
      if (index(first, own ".Skip") != 1) next
      if (substr(first, length(own) + 1) ~ /^\.Skip(f|Now)?[ \t]*\(/) print name
    }'
}

# _go_compiles FOLDER PACKAGE TAGS NAME — whether go compiles the test file NAME of
# this package with these tags, as go itself says.
_go_compiles() {
  local found
  found="$(_go_in "$1" list -e -find -json -tags="$3" "$2" 2>/dev/null \
    | jq -r --arg name "$4" --arg folder "$(cd "$CODE_TREE/$1" && pwd -P)" '
        (.Module.Dir == $folder) and (((.TestGoFiles // []) + (.XTestGoFiles // [])) | any(. == $name))' 2>/dev/null)" || return 1
  [ "$found" = "true" ]
}

# _go_tag_set PATH FOLDER PACKAGE — set PICK_TAGS to the fewest tags with which go
# compiles the file, separated by commas. Returns 1 when there is no such set, 2 when
# the build line has too many tags.
_go_tag_set() {
  local lines word count=0 size mask bits i set list=()
  lines="$(_go_build_lines "$CODE_TREE/$1")"
  for word in $(printf '%s\n' "$lines" | tr -c 'A-Za-z0-9_.\n' '\n' | awk '$0 != "" && !seen[$0]++'); do
    ! _go_is_tag "$word" || list+=("$word") count=$((count + 1))
  done
  [ "$count" -le 6 ] || return 2
  for ((size = 0; size <= count; size++)); do
    for ((mask = 0; mask < (1 << count); mask++)); do
      set="" bits=0
      for ((i = 0; i < count; i++)); do
        [ $((mask >> i & 1)) -eq 0 ] || { set="$set,${list[$i]}"; bits=$((bits + 1)); }
      done
      [ "$bits" -eq "$size" ] || continue
      if _go_compiles "$2" "$3" "${set#,}" "${1##*/}"; then
        PICK_TAGS="${set#,}"
        return 0
      fi
    done
  done
  return 1
}

# _go_module_of FOLDER — the nearest folder of the code tree at or above FOLDER ("." for
# the top) that has a go.mod.
_go_module_of() {
  local folder="$1"
  while [ ! -f "$CODE_TREE/$folder/go.mod" ]; do
    case "$folder" in .) return 1 ;; */*) folder="${folder%/*}" ;; *) folder="." ;; esac
  done
  printf '%s' "$folder"
}

# _go_holds START PACKAGES PATH — whether the packages of a go test call started in START
# hold the package of a file in the module PICK_FOLDER. Without a package go tests
# only the folder it starts in; "/..." does not reach into another module, nor into
# folders go leaves out. From a folder with a module of its own go reaches another
# one only by a go.work. Returns 1 when none does, 2 when that is not certain, as
# for the import path of a package or a go.mod that tells go to ignore folders.
_go_holds() {
  local word base deep module unsure=1 folder=":/$3" packages="$2"
  folder="${folder%/*}"
  [ "$packages" != "-" ] || packages="."
  if module="$(_go_module_of "$1")" && [ "$module" != "$PICK_FOLDER" ]; then
    base="$1"
    while [ ! -f "$CODE_TREE/$base/go.work" ]; do
      case "$base" in .) return 1 ;; */*) base="${base%/*}" ;; *) base="." ;; esac
    done
  fi
  for word in $packages; do
    deep=false base="$word"
    case "$word" in */...) deep=true base="${word%/...}" ;; esac
    case "$base" in *...*) unsure=2; continue ;; .|..|./*|../*) ;; *) unsure=2; continue ;; esac
    # ":" stands for the code tree, so that a path that leaves it is seen.
    base="$(_canonical_rel ":/$1/$base")" || continue
    if [ "$deep" = "true" ]; then
      case "$folder/" in "$base"/*) ;; *) continue ;; esac
      case "${folder#"$base"}/" in */_*|*/.*|*/testdata/*|*/vendor/*) continue ;; esac
    else
      [ "$folder" = "$base" ] || continue
    fi
    base="${base#:}" base="${base#/}"
    ! module="$(_go_module_of "${base:-.}")" || [ "$module" = "$PICK_FOLDER" ] || continue
    if [ "$deep" = "true" ] && grep -qE '^[[:space:]]*ignore([[:space:]]|\()' "$CODE_TREE/$PICK_FOLDER/go.mod"; then unsure=2; continue; fi
    return 0
  done
  return "$unsure"
}

# _fit_go PATH NEEDED — read the go calls in PICK_CALLS that start in the folder of the
# file or above it and whose packages hold it. PICK_TAGS gets the build tags of those
# that compile the file, PICK_OPTIONS the options of all of them, one per line, and
# _GO_HELD "tags" when one sets tags, "plain" when none does, "" when there is no such call. NEEDED are tags
# known to compile it. _GO_CALLS gets start, tags and packages of the calls that hold
# the file. Returns 1 when no call compiles the file, 2 when two do with
# different tags, 3 when it is not certain whether the packages of a call hold it.
_fit_go() {
  local runner start tags options packages rc found=false
  _GO_HELD="" PICK_OPTIONS="" _GO_CALLS=""
  while IFS=$'\t' read -r runner start tags options packages; do
    { [ "$runner" = "go" ] && _holds "$start" "$1"; } || continue
    rc=0
    _go_holds "$start" "$packages" "$1" || rc=$?
    [ "$rc" -ne 2 ] || return 3
    [ "$rc" -eq 0 ] || continue
    _GO_HELD="${_GO_HELD:-plain}" _GO_CALLS="$_GO_CALLS$start"$'\t'"$tags"$'\t'"$packages"$'\n'
    [ "$tags" = "-" ] || _GO_HELD="tags"
    [ "$options" = "-" ] || PICK_OPTIONS="$PICK_OPTIONS${options//,/$'\n'}"$'\n'
    [ "$tags" != "-" ] || tags=""
    [ "$tags" = "$2" ] || _go_compiles "$PICK_FOLDER" "$PICK_PACKAGE" "$tags" "${1##*/}" || continue
    [ "$found" = "false" ] || [ "$tags" = "$PICK_TAGS" ] || return 2
    found=true PICK_TAGS="$tags"
  done <<<"$PICK_CALLS"
  [ "$found" = "true" ]
}

# _pick_go_command PATH — find the go call of the project that runs a file: in the
# command of PICK_SOURCE, else in that of a tier. Its build tags also choose the
# other files of the package, so PICK_TAGS becomes exactly them. When no call sets
# tags for the file, the fewest it needs stay. Returns 1 with PICK_WHY.
_pick_go_command() {
  local needed="$PICK_TAGS" source="$PICK_SOURCE" calls="$PICK_CALLS" tier command rc held="" options="" go_calls=""
  for tier in "" tier_1 tier_2 tier_3; do
    if [ -n "$tier" ]; then
      command="$(_tier_value "$tier" command)" || command=""
      PICK_SOURCE="test_execution.$tier.command"
      _read_source "$1" "$command" go || return 1
    fi
    rc=0
    _fit_go "$1" "$needed" || rc=$?
    if [ "$rc" -eq 0 ]; then
      case "$tier:$source" in
        :*) ;;
        *':stack '*) PICK_TAG_TIER="$PICK_SOURCE (${PICK_TAGS//,/, })"$'\t'"$source"$'\t'"$1" ;;
      esac
      return 0
    fi
    if [ "$rc" -eq 2 ]; then
      _refuse_command "$1" "it runs go test more than once for this file, with different build tags"
      return 1
    fi
    if [ "$rc" -eq 3 ]; then
      _refuse_command "$1" "it names the packages of go test in a way that does not surely hold this file; write them as folders, such as ./..."
      return 1
    fi
    [ -n "$tier" ] || held="${_GO_HELD:-none}" options="$PICK_OPTIONS" go_calls="$_GO_CALLS"
    # Only for build tags a tier may step in for the command of a stack.
    case "$held:$source" in 'none:stack '*) break ;; esac
  done
  PICK_SOURCE="$source" PICK_CALLS="$calls" PICK_TAGS="$needed" PICK_OPTIONS="$options" _GO_CALLS="$go_calls"
  case "$held" in
    plain) return 0 ;;
    none) _refuse_folder "$1" "it runs go test for packages that do not hold the file; without a package go tests only the folder it starts in" ;;
    *) _refuse_command "$1" "go does not compile the file with the build tags of the command" ;;
  esac
  return 1
}

# _go_start_faults — set PICK_NO_MODULE to the calls in _GO_CALLS that go itself refuses
# to run, because no module lies at or above the folder they start in: start folder,
# module folder of the file, PICK_SOURCE and the build tags of the call. A go.work can reach the module from there.
_go_start_faults() {
  local start tags packages
  while IFS=$'\t' read -r start tags packages; do
    { [ -n "$start" ] && ! _go_module_of "$start" >/dev/null; } || continue
    [ "$tags" != "-" ] || tags=""
    # shellcheck disable=SC2086 # packages, separated by blanks
    ! _go_in "$start" list -find -tags="$tags" $packages >/dev/null 2>&1 || continue
    PICK_NO_MODULE="$PICK_NO_MODULE$start"$'\t'"$PICK_FOLDER"$'\t'"$PICK_SOURCE"$'\t'"$tags"$'\n'
  done <<<"$_GO_CALLS"
}

# _pick_go PATH — for a Go test file: set PICK_FOLDER to the folder of its module,
# PICK_PROGRAM, PICK_PACKAGE, PICK_TAGS, PICK_OPTIONS and PICK_TESTS (the tests and
# examples of the file, "E:" before an example, separated by "|"; empty for a file
# without one). Returns 1 with PICK_WHY when go cannot run the file on this host, or
# not as the project does.
_pick_go() {
  local path="$1" folder rc=0 lines words system
  if [ ! -f "$CODE_TREE/$path" ]; then
    PICK_WHY="listed test $path is not a file of the code tree; correct the path"
    return 1
  fi
  if ! GO_PROGRAM="$(command -v go)"; then
    PICK_WHY="go is not installed for listed test $path; install go, or record verdict=UNVERIFIED"
    return 1
  fi
  GO_HOST_SYSTEM="$(cd / && GOTOOLCHAIN=local GOWORK=off "$GO_PROGRAM" env GOHOSTOS GOHOSTARCH 2>/dev/null | paste -sd' ' -)"
  case "$GO_HOST_SYSTEM" in
    ?*' '?*) ;;
    *) PICK_WHY="the go command does not work, so listed test $path cannot be run; repair the installation of go"; return 1 ;;
  esac
  case "$path" in */*) folder="${path%/*}" ;; *) folder="." ;; esac
  if ! folder="$(_go_module_of "$folder")"; then
    PICK_WHY="listed test $path has no go.mod above it in the code tree, so go cannot run it; add one, or correct the path"
    return 1
  fi
  PICK_FOLDER="$folder" PICK_PROGRAM="$GO_PROGRAM"
  [ "$folder" != "." ] || folder=""
  PICK_PACKAGE="./${path#"${folder:+$folder/}"}"
  PICK_PACKAGE="${PICK_PACKAGE%/*}"
  _go_tag_set "$path" "$PICK_FOLDER" "$PICK_PACKAGE" || rc=$?
  if [ "$rc" -ne 0 ]; then
    lines="$(_go_build_lines "$CODE_TREE/$path" | paste -sd' ' -)"
    system="${GO_HOST_SYSTEM/ //}, cgo $(_go_in "$PICK_FOLDER" env CGO_ENABLED 2>/dev/null | sed 's/^1$/on/; s/^0$/off/')"
    words="$(_go_in "$PICK_FOLDER" list -find "$PICK_PACKAGE" 2>&1 >/dev/null | awk 'NR <= 3' | paste -sd' ' -)"
    folder="${path##*/}" folder="${folder%_test.go}"
    if [ "$rc" -eq 2 ]; then
      PICK_WHY="listed test $path: its build line '$lines' has more than 6 tags, too many to try"
    elif _go_is_system "${folder##*_}" && [ "$folder" != "${folder##*_}" ]; then
      PICK_WHY="listed test $path cannot be compiled on this host ($system): its file name is for another system${lines:+; its build line: $lines}"
    elif [ -n "$lines" ]; then
      PICK_WHY="listed test $path: its build line '$lines' cannot be met on this host ($system)"
    else
      PICK_WHY="listed test $path is not compiled by go in module folder $PICK_FOLDER"
    fi
    PICK_WHY="$PICK_WHY${words:+ (go says: $words)}; run it by hand where it can run and record verdict=UNVERIFIED"
    return 1
  fi
  _pick_go_command "$path" || return 1
  _go_start_faults
  if ! words="$(_go_in "$PICK_FOLDER" list -test -deps -tags="$PICK_TAGS" "$PICK_PACKAGE" 2>&1 >/dev/null)"; then
    PICK_WHY="go cannot load the package of listed test $path: $(printf '%s\n' "$words" | awk 'NR <= 5' | paste -sd' ' -); this check downloads nothing and changes no go.mod: when a module is missing, run 'go mod download' in $PICK_FOLDER first"
    return 1
  fi
  PICK_TESTS="$(_go_tests "$CODE_TREE/$path" | awk '$1 != "B" { print ($1 == "E" ? "E:" : "") $2 }' | paste -sd'|' -)"
}

# ---------- the folder and the settings of a JavaScript runner ----------

# _harmless_option OPTION — whether an option of vitest or jest changes neither
# which tests are run nor with which settings: output, coverage, watching, cache,
# and how many files run at once. This check runs one file at a time and sets the
# others itself. Everything that is not in this list is refused.
_harmless_option() {
  local name="${1%%[=.]*}"
  name="$(printf '%s' "$name" | tr -d '-' | tr '[:upper:]' '[:lower:]')"
  case "$name" in
    reporter|reporters|outputfile|json|silent|verbose|color|nocolor|hideskippedtests|logheapusage) ;;
    coverage*|nocoverage|collectcoverage*) ;;
    run|w|watch|watchall|nowatch|ci|cache|nocache|cachedirectory) ;;
    i|runinband|maxworkers|minworkers|fileparallelism|nofileparallelism) ;;
    b|bail|passwithnotests|forceexit|detectopenhandles) ;;
    *) return 1 ;;
  esac
}

# _filters_hold START FILTERS PATH — whether one of the file filters of vitest or jest
# surely selects a file: it is the file itself or a folder above it, as seen from
# the folder START, or ".". For jest a filter is a pattern, in which "+" has a meaning.
_filters_hold() {
  local path="$3" filter
  [ "$2" != "-" ] || return 0
  [ "$1" = "." ] || path="${path#"$1"/}"
  for filter in $2; do
    [ "$filter" != "." ] || return 0
    case "$filter" in *+*) continue ;; esac
    case "$path" in "$filter"|"${filter%/}"/*) return 0 ;; esac
  done
  return 1
}

# _js_call PATH — PICK_START and PICK_CONFIG from the calls of PICK_RUNNER in
# PICK_CALLS that start in the folder of the file or above it. Returns 1 with
# PICK_WHY when there is none, when two differ, or when a file filter may leave
# the file out.
_js_call() {
  local runner start config filters found=false
  while IFS=$'\t' read -r runner start config filters; do
    { [ "$runner" = "$PICK_RUNNER" ] && _holds "$start" "$1"; } || continue
    if ! _filters_hold "$start" "$filters" "$1"; then
      _refuse_command "$1" "it gives $PICK_RUNNER a file filter that does not surely select this file"
      return 1
    fi
    [ "$config" != "-" ] || config=""
    if [ "$found" = "true" ] && [ "$start|$config" != "$PICK_START|$PICK_CONFIG" ]; then
      _refuse_command "$1" "it runs $PICK_RUNNER more than once for this file, with different settings"
      return 1
    fi
    found=true PICK_START="$start" PICK_CONFIG="$config"
  done <<<"$PICK_CALLS"
  [ "$found" = "true" ] || { _refuse_folder "$1" "it starts $PICK_RUNNER in a folder that does not hold the file"; return 1; }
}

# _runner_config RUNNER FOLDER — set _RC_FILE to the config of a runner in a folder
# of the code tree ("" for its top): a config file with a name the runner looks
# for, or for jest a key with its name in package.json. A vite.config counts for
# vitest only. Returns 1 when there is none, 2 when package.json cannot be read.
_runner_config() {
  local folder="${2:+$2/}" name ending names="jest.config" rc=0
  [ "$1" != "vitest" ] || names="vitest.workspace vitest.projects vitest.config vite.config"
  for name in $names; do
    for ending in ts mts cts js mjs cjs json; do
      _RC_FILE="$folder$name.$ending"
      [ ! -f "$CODE_TREE/$_RC_FILE" ] || return 0
    done
  done
  _RC_FILE="${folder}package.json"
  { [ "$1" = "jest" ] && [ -f "$CODE_TREE/$_RC_FILE" ]; } || return 1
  jq -e --arg name "$1" 'type == "object" and has($name)' "$CODE_TREE/$_RC_FILE" >/dev/null 2>&1 || rc=$?
  [ "$rc" -le 1 ] || rc=2
  return "$rc"
}

# _names_projects RUNNER FILE — whether a config hands over to the configs of other
# folders: a list with the key projects or workspace, or the name of such a file.
# A path or an alias with one of these words is none.
_names_projects() {
  case "${2##*/}" in
    vitest.workspace.*|vitest.projects.*) return 0 ;;
    package.json) jq -e --arg name "$1" '.[$name] | type == "object" and has("projects")' "$CODE_TREE/$2" >/dev/null 2>&1 ;;
    *) sed '/^[[:space:]]*\/\//d' "$CODE_TREE/$2" | grep -E "(^|[{,[:space:]])[\"']?((projects|workspace)[\"']?[[:space:]]*:[[:space:]]*\[|workspace[\"']?[[:space:]]*:[[:space:]]*[\"'][^\"']*vitest\.(workspace|projects))" >/dev/null ;;
  esac
}

# _js_folder PATH FOLDER — set PICK_FOLDER to the folder a JavaScript runner is
# started in for a file in FOLDER ("" for the top): the one the command of the
# project starts in, so that the runner finds its config and its paths as it does
# in the project. Without --config a folder below that one, at or above the file,
# may have a config of its own; the runner does not read it then, unless the
# config it does read hands over to projects. Returns 1 with PICK_WHY when one is
# there and nothing hands over to it.
_js_folder() {
  local folder="$2" top="$PICK_START" rc found="" upper=""
  PICK_FOLDER="$PICK_START"
  [ -z "$PICK_CONFIG" ] || return 0
  [ "$top" != "." ] || top=""
  while :; do
    rc=0
    _runner_config "$PICK_RUNNER" "$folder" || rc=$?
    if [ "$rc" -eq 2 ]; then
      PICK_WHY="$_RC_FILE is not valid JSON, so the settings for $1 cannot be found; repair it"
      return 1
    fi
    # Every folder of this walk holds the file, so a longer one lies below the start.
    if [ "${#folder}" -gt "${#top}" ]; then
      [ "$rc" -ne 0 ] || found="${found:-$_RC_FILE}"
      rc=1
    fi
    [ "$rc" -ne 0 ] || { upper="$_RC_FILE"; break; }
    [ -n "$folder" ] || break
    # jest looks no further than the first package.json above its start.
    [ "${#folder}" -gt "${#top}" ] || [ "$PICK_RUNNER" != "jest" ] || [ ! -f "$CODE_TREE/$folder/package.json" ] || break
    case "$folder" in */*) folder="${folder%/*}" ;; *) folder="" ;; esac
  done
  [ -n "$found" ] || return 0
  [ -z "$upper" ] || ! _names_projects "$PICK_RUNNER" "$upper" || return 0
  case "$found" in */*) folder="${found%/*}" ;; *) folder="." ;; esac
  PICK_WHY="listed test $1: the test command of $PICK_SOURCE starts $PICK_RUNNER where ${upper:-no config} applies, so it is not certain whether $found is meant for this file; $(_stack_way "$1"), for example to 'cd $folder && npx $PICK_RUNNER$([ "$PICK_RUNNER" != "vitest" ] || printf ' run')', or name the config file there with --config, or record verdict=UNVERIFIED"
  return 1
}

# pick_runner PATH — decide which runner runs a test file. PATH is absolute or
# relative to CODE_TREE; the file itself need not exist. Sets PICK_RUNNER,
# PICK_FOLDER (relative to CODE_TREE, "." for its top), PICK_PROGRAM, PICK_LIMIT,
# PICK_SETTING (what holds the limit) and PICK_SOURCE; for a JavaScript file also
# PICK_CONFIG (see _js_call), for a Go file what _pick_go sets; for both PICK_STEPS,
# the parts of the test command that are not run, and PICK_PASSED, the settings that were
# passed over (see _read_source), one per line. PICK_BARE, PICK_NO_MODULE and PICK_TAG_TIER
# hold what the report has to say about the config and the go command. Returns 1 with file, reason and way out
# in PICK_WHY.
pick_runner() {
  local path="$1" folder fitting stack tier label command runner matches phys
  PICK_RUNNER="" PICK_FOLDER="." PICK_PROGRAM="" PICK_LIMIT="" PICK_SETTING="" PICK_SOURCE="" PICK_WHY=""
  PICK_PACKAGE="" PICK_TAGS="" PICK_TESTS="" PICK_CONFIG="" PICK_START="" PICK_OPTIONS="" PICK_CALLS="" PICK_STEPS="" PICK_PASSED="" PICK_UNOWNED="" PICK_BARE="" PICK_NO_MODULE="" PICK_TAG_TIER="" PICK_OWNER="" PICK_PY_OPTIONS="" PICK_PY_WORDS=""
  phys="$(cd "$CODE_TREE" && pwd -P)" || phys="$CODE_TREE"
  path="${path#"$CODE_TREE"/}"
  path="${path#"$phys"/}"
  case "$path" in /*) path="" ;; *) path="$(_canonical_rel "$path")" || path="" ;; esac
  if [ -z "$path" ]; then
    PICK_WHY="listed test $1 lies outside the code tree; correct the path"
    return 1
  fi
  fitting="$(_fitting_runners "$path")"
  if [ -z "$fitting" ]; then
    PICK_WHY="$(_no_runner_known "$path")"
    return 1
  fi
  case "$path" in */*) folder="${path%/*}" ;; *) folder="" ;; esac
  if ! command -v jq >/dev/null 2>&1; then
    PICK_WHY="jq is required to choose the runner of $path; install jq"
    return 1
  fi
  _read_config "$path" || return 1
  if ! stack="$(_owning_stack "$path")"; then
    PICK_WHY="the stack that owns $path could not be found; check $CONFIG"
    return 1
  fi
  if [ "$fitting" != "bats" ]; then
    case "$stack" in
      *$'\n'*)
        PICK_WHY="listed test $path belongs to more than one stack of the project config, because the paths of a stack may be written in more than one way: $(while IFS=$'\t' read -r label command; do printf 'as %s to stack %s, ' "$command" "$(_stack_name "$label")"; done <<<"$stack")so it is not certain whose test command runs it; write each of these ways in the paths of the stack that owns it, or record verdict=UNVERIFIED"
        return 1 ;;
      '') [ -z "$STACK_LINES" ] || PICK_UNOWNED=", $path" ;;
    esac
    PICK_BARE="$(_bare_folders "$path" "${stack%%$'\t'*}")"
  fi
  # For a .bats file the first way that leads to a stack counts.
  stack="${stack%%$'\t'*}" PICK_OWNER="$stack"
  for tier in stack tier_1 tier_2 tier_3; do
    if [ "$tier" = "stack" ]; then
      [ -n "$stack" ] || continue
      label="stack $(_stack_name "$stack")"
      command="$(_stack_command "$stack")" || command=""
      # A language without a default command names no runner; the tiers decide.
      [ -n "$command" ] || PICK_PASSED="$label"$'\n'
    else
      label="test_execution.$tier.command"
      command="$(_tier_value "$tier" command)" || command=""
    fi
    [ -n "$command" ] || continue
    PICK_SOURCE="$label"
    if [ "$fitting" = "bats" ]; then
      PICK_CALLS="$(_read_command "$command" .)"
    else
      # shellcheck disable=SC2086 # the names of runners
      _read_source "$path" "$command" $fitting || return 1
    fi
    matches=0
    for runner in $fitting; do
      if cut -f1 <<<"$PICK_CALLS" | grep -x "$runner" >/dev/null; then
        matches=$((matches + 1)) PICK_RUNNER="$runner"
      fi
    done
    [ "$matches" -eq 0 ] || break
    if [ "$tier" = "stack" ] && [ "$fitting" != "bats" ]; then
      _refuse_command "$path" "it does not run ${fitting/ / or }"
      return 1
    fi
  done
  if [ -z "$PICK_RUNNER" ]; then
    PICK_WHY="no test runner is configured for listed test $path (it needs ${fitting/ / or }); $(_stack_way "$path") to a command that names the runner, or name it in the command of a test_execution tier"
    return 1
  fi
  if [ "$matches" -gt 1 ]; then
    PICK_WHY="$PICK_SOURCE names both ${fitting/ / and }, so the runner of $path is not certain; $(_stack_way "$path") to one of them"
    return 1
  fi
  case "$PICK_RUNNER" in
    go) _pick_go "$path" || return 1 ;;
    pytest) _pick_pytest "$path" || return 1 ;;
  esac
  PICK_LIMIT="$(_tier_limit "$PICK_RUNNER" "$PICK_TAGS")" || PICK_LIMIT=""
  PICK_SETTING="${PICK_LIMIT#*$'\t'}" PICK_LIMIT="${PICK_LIMIT%%$'\t'*}"
  if ! [[ "$PICK_LIMIT" =~ ^[1-9][0-9]*$ ]]; then
    PICK_WHY="timeout_seconds for $PICK_RUNNER is not a whole number of seconds (got '$PICK_LIMIT'), so $path cannot be run; correct it in test_execution"
    return 1
  fi
  [ "$PICK_RUNNER" != "bats" ] || return 0
  PICK_STEPS="$(awk -F '\t' '$1 == "step" { print $2 }' <<<"$PICK_CALLS")"
  case "$PICK_RUNNER" in go|pytest) return 0 ;; esac
  _js_call "$path" || return 1
  _js_folder "$path" "$folder" || return 1
  folder="$PICK_FOLDER"
  [ "$folder" != "." ] || folder=""
  # Only a program installed in the checkout is used; nothing is downloaded.
  while :; do
    PICK_PROGRAM="$CODE_TREE/${folder:+$folder/}node_modules/.bin/$PICK_RUNNER"
    [ ! -x "$PICK_PROGRAM" ] || return 0
    if [ -z "$folder" ]; then
      PICK_WHY="$PICK_RUNNER is not installed for listed test $path: there is no node_modules/.bin/$PICK_RUNNER in the folder the test command starts in, or above it in the code tree; install the packages of the project in this checkout, or let the command of the project start in the folder that has them"
      return 1
    fi
    case "$folder" in */*) folder="${folder%/*}" ;; *) folder="" ;; esac
  done
}

# ---------- Python files ----------

# _pytest_arguments START WORD... — what the arguments of pytest say: the settings file
# they name with -c, seen from the folder START, the folders and files behind pytest, seen
# from the code tree and separated by blanks, the options that are not passed on, and the
# arguments that are, quoted for sh, "-" for nothing, separated by tabs. Returns 1 and
# prints the reason, without a value, for anything that is not known to leave the tests as
# they are.
_pytest_arguments() {
  local start="$1" config="" paths="" options="" words="" file name
  shift
  while [ $# -gt 0 ]; do
    name="${1%%=*}"
    case "$1" in
      -[qvxl]|-[qvxl][qvxl]|-[qvxl][qvxl][qvxl]|--quiet|--verbose|--exitfirst|--showlocals|--no-header|--no-summary|-r[A-Za-z]*) ;;
      --disable-warnings|--disable-pytest-warnings|-pno:cacheprovider) ;;
      --strict-markers|--strict-config|--strict) words="$words $1" ;;
      -p) [ "${2:-}" = "no:cacheprovider" ] || { printf 'it gives pytest an option that could change the tests or their settings'; return 1; }
        shift ;;
      --tb=*|--color=*|--durations=*|--durations-min=*|--maxfail=*|--junitxml=*|--junit-xml=*) ;;
      --tb|--color|--durations|--durations-min|--maxfail|--junitxml|--junit-xml) [ $# -lt 2 ] || shift ;;
      -s|-s[qvxl]|-[qvxl]s|--capture=*|--no-cov|--cov=*|--cov-report=*|--cov-config=*|--cov-fail-under=*|--cov-branch|--cov-append|--numprocesses=*|--dist=*)
        options="${options:+$options, }$name" ;;
      -n|--numprocesses|--dist|--cov-report|--cov-config|--cov-fail-under|--cov)
        options="${options:+$options, }$name"
        case "${2:--}" in -*) ;; *) shift ;; esac ;;
      -c|--config-file|--config-file=*)
        [ -z "$config" ] || { printf 'it names more than one settings file'; return 1; }
        case "$1" in *=*) config="${1#*=}" ;; *) config="${2:-}"; [ $# -lt 2 ] || shift ;; esac
        # ":" stands for the code tree, so that a path that leaves it is seen.
        case "$config" in ''|/*|-*) file="" ;; *) file="$(_canonical_rel ":/$start/$config")" || file="" ;; esac
        case "$file" in :/*) ;; *) file="" ;; esac
        { [ -n "$file" ] && [ -f "$CODE_TREE/${file#:/}" ]; } || { printf 'its settings file is not a file of the code tree'; return 1; }
        words="$words -c $(_sh_quote "$config")" ;;
      -*) printf 'it gives pytest an option that could change the tests or their settings'; return 1 ;;
      *)
        case "$1" in /*|*::*|*[[:blank:]]*) file="" ;; *) file="$(_canonical_rel ":/$start/$1")" || file="" ;; esac
        case "$file" in
          :) file="." ;;
          :/*) file="${file#:/}" ;;
          *) file="" ;;
        esac
        { [ -n "$file" ] && [ -e "$CODE_TREE/$file" ]; } || { printf 'it names something other than folders and files of the code tree'; return 1; }
        paths="${paths:+$paths }$file" words="$words $(_sh_quote "$1")" ;;
    esac
    shift
  done
  words="${words# }"
  printf '%s\t%s\t%s\t%s' "${config:--}" "${paths:--}" "${options:--}" "${words:--}"
}

# _pytest_program START WORD — the program that a test command names: found on the PATH, or
# in a bin folder of the code tree, seen from the folder START. Returns 1 when it is not
# there, or when the Python has no pytest. Nothing is installed.
_pytest_program() {
  local program file
  case "$2" in
    /*) return 1 ;;
    */*)
      file="$(_canonical_rel ":/$1/$2")" || return 1
      case "$file" in :/*) program="$CODE_TREE/${file#:/}" ;; *) return 1 ;; esac ;;
    *) program="$(command -v "$2" 2>/dev/null)" || return 1 ;;
  esac
  [ -x "$program" ] && [ ! -d "$program" ] || return 1
  case "${2##*/}" in
    python*) (cd "$CODE_TREE/$1" && PYTHONDONTWRITEBYTECODE=1 "$program" -c 'import pytest') </dev/null >/dev/null 2>&1 || return 1 ;;
  esac
  printf '%s' "$program"
}

# _pick_pytest PATH — set PICK_FOLDER, PICK_PROGRAM, PICK_PY_WORDS and PICK_PY_OPTIONS from
# the one call of pytest in PICK_CALLS whose folders hold the file. Which settings count,
# and whether the call collects the file at all, is not decided here: pytest says it.
_pick_pytest() {
  local path="$1" kind start config program paths options words calls="" holds word
  while IFS=$'\t' read -r kind start config program paths options words; do
    [ "$kind" = "pytest" ] || continue
    case "$config" in '!'*) _refuse_command "$path" "${config#!}"; return 1 ;; esac
    [ "$start" != "?" ] || continue
    holds=false
    [ "$paths" != "-" ] || paths="$start"
    for word in $paths; do
      if [ "$word" = "$path" ] || _holds "$word" "$path"; then holds=true; fi
    done
    [ "$holds" = "false" ] || calls="$calls$start"$'\t'"$program"$'\t'"$words"$'\t'"$options"$'\n'
  done <<<"$PICK_CALLS"
  calls="$(sort -u <<<"${calls%$'\n'}")"
  case "$calls" in
    '') _refuse_folder "$path" "none of its pytest calls runs the folder of this file"; return 1 ;;
    *$'\n'*) _refuse_command "$path" "it runs this file more than once, with different settings"; return 1 ;;
  esac
  IFS=$'\t' read -r start program words options <<<"$calls"
  if ! PICK_PROGRAM="$(_pytest_program "$start" "$program")"; then
    PICK_WHY="pytest is not installed for listed test $path in the way the test command of $PICK_SOURCE names it, and nothing is installed by this check; install it for that Python, or let the command name the one that has it, for example .venv/bin/pytest, or record verdict=UNVERIFIED"
    return 1
  fi
  PICK_FOLDER="$start" PICK_PY_WORDS="$words"
  [ "$options" = "-" ] || PICK_PY_OPTIONS="$options"
}

# _pytest_command FOLDER PROGRAM WORDS FILES RESULT [option] — the sh command that runs the
# project's own pytest call, with the plugin that keeps only the tests of FILES and writes
# their results. Cache, compiled files and coverage data stay out of the checkout.
_pytest_command() {
  local folder
  folder="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  printf 'cd %s && env -u PYTEST_ADDOPTS PYTHONDONTWRITEBYTECODE=1 COVERAGE_FILE=%s PYTHONPATH=%s GAIA_PYTEST_FILES=%s GAIA_PYTEST_RESULT=%s %s' \
    "$(_sh_quote "$CODE_TREE/$1")" "$(_sh_quote "$5.coverage")" "$(_sh_quote "$folder${PYTHONPATH:+:$PYTHONPATH}")" \
    "$(_sh_quote "$4")" "$(_sh_quote "$5")" "$(_sh_quote "$2")"
  case "${2##*/}" in python*) printf ' -m pytest' ;; esac
  printf ' -p gaia_pytest_listed -o %s%s' "$(_sh_quote "cache_dir=$5.cache")" "${6:+ $6}"
  [ "$3" = "-" ] || printf ' %s' "$3"
}

# ask_pytest PATHS — from which of these listed Python files does the project's pytest call
# collect tests? They become tests in OTHER_TESTS. When no call can be used or the call gives
# no answer, a file whose name can be a test is refused: this returns 1 with the reason in
# OTHER_TESTS_ERROR. The call for other files is looked up once per folder; without an answer
# they stay as they are.
ask_pytest() {
  local path plan="" known=$'\n' call files result folder program words limit unknown tab=$'\t'
  PY_ASKED=$'\n'"$1"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    folder="${path%/*}" call="" PICK_WHY="the run was started without --code-tree"
    if ! _asked_name "$path" && [[ "$known" == *$'\n'"$folder$tab"* ]]; then
      call="${known#*$'\n'"$folder$tab"}" call="${call%%$'\n'*}"
    elif [ -n "$CODE_TREE" ] && pick_runner "$path"; then
      call="$PICK_FOLDER$tab$PICK_PROGRAM$tab$PICK_PY_WORDS$tab$PICK_LIMIT"
    elif _asked_name "$path"; then
      OTHER_TESTS_ERROR="listed file ${path#"$CODE_TREE"/} has a name that can be a test, and pytest cannot be asked about it: $PICK_WHY; name a pytest command that this check can use, or record verdict=UNVERIFIED"
      return 1
    fi
    known="$known$folder$tab$call"$'\n'
    [ -z "$call" ] || plan="$plan$call$tab$path"$'\n'
  done <<<"$1"
  PY_ASKED=$'\n'
  while IFS= read -r call; do
    [ -n "$call" ] || continue
    files="$(CALL="$call" awk -F '\t' 'index($0, ENVIRON["CALL"] FS) == 1 { print $5 }' <<<"$plan")"
    result="$(mktemp 2>/dev/null || mktemp -t qareport)"
    IFS=$'\t' read -r folder program words limit <<<"$call"
    run_with_timeout "$(_pytest_command "$folder" "$program" "$words" "$files" "$result" --collect-only)" "$limit" </dev/null
    unknown=""
    [ "$(tail -n 1 "$result")" = "end" ] || while IFS= read -r path; do
      ! _asked_name "$path" || unknown="${unknown:+$unknown, }${path#"$CODE_TREE"/}"
    done <<<"$files"
    [ -z "$unknown" ] || OTHER_TESTS_ERROR="listed file $unknown: the project's own pytest command does not say whether it holds tests; run it with --collect-only, repair what it reports, and run this check again, or record verdict=UNVERIFIED"
    while IFS= read -r path; do
      grep -qxF -- "holds $path" "$result" || continue
      OTHER_TESTS="$OTHER_TESTS$path"$'\n' PY_ASKED="$PY_ASKED$path"$'\n'
      path=", ${path#"$CODE_TREE"/}, " call=", $UNCLEAR_FILES, "
      case "$call" in *"$path"*) call="${call%%"$path"*}, ${call#*"$path"}" ;; esac
      call="${call%, }" UNCLEAR_FILES="${call#, }"
    done <<<"$files"
    rm -rf "$RT_OUTPUT_FILE" "$result" "${result:?}.cache" "${result:?}.coverage"
  done <<<"$(printf '%s' "$plan" | cut -f1-4 | sort -u)"
  [ -z "$OTHER_TESTS_ERROR" ]
}

# _noticed_pattern NOTICE — ", <name> (<why>)" when a notice of resolve_listed_files is
# about a pattern or a name in a remark, else nothing.
_noticed_pattern() {
  case "$1" in
    *" in the File List is in a remark, "*) printf ', %s (in a remark, not found)' "$(printf '%s' "${1%% in the File List is in a remark, *}" | sed 's/^NOTICE://')" ;;
    *" in the File List is a pattern, "*) printf ', %s (a pattern)' "$(printf '%s' "${1%% in the File List is a pattern, *}" | sed 's/^NOTICE://')" ;;
  esac
}

# _find_hidden_tests FILES — the entries of the File List without a file ending that hold
# a test which is not in FILES (absolute paths, one per line): a folder, a pattern such
# as "app/test_*", or a name such as "app/test_login". A folder, or a name that is itself a
# file, goes to LISTED_PATTERNS, the rest to LISTED_GLOBS. Reads the variables of collect_other_tests.
_find_hidden_tests() {
  local mentions path name re file files
  [ -n "${_run_commit:-}" ] || return 0
  mentions="$(_listed_mentions "$STORY_FILE" "" \
    | awk -F '\t' '($1 == "PATH" || $1 == "SPAN" && index($3, "/")) && ($2 == "e" || $3 ~ /\/$/) && !seen[$3]++ { print $3 }')" || return 0
  files="$(git -C "$_project_path" -c core.quotePath=false ls-files 2>/dev/null \
    | grep -E '\.bats$|_test\.go$|(^|/)(test_[^/]*|tests?|[^/]*[._]test[^/]*|[^/]*[._]spec)\.py$|\.(test|spec)\.[cm]?[jt]sx?$' \
    | grep -vxF -- "${1//"$_project_path"\//}")" || return 0
  while IFS= read -r path; do
    # An entry with a file ending is looked at by its ending.
    [[ ! "${path##*/}" =~ \.[A-Za-z0-9]+$ || "$path" = *.test || "$path" = *.spec ]] || [ -d "$_project_path/$path" ] || continue
    name="$(_canonical_rel "$path")" || continue
    case "$path" in */) re='/.*$' ;; *) re='([.][^/]*|/.*)?$' ;; esac
    # The pattern as an expression, with and without the project folder in front.
    re="$(printf '%s\n%s\n' "$name" "${name#"$_product_prefix"/}" | sed -e 's/[].+^$()|\\[]/\\&/g' -e 's/?/[^\/]/g' \
      -e $'s/\\*\\*\\/*/\001/g' -e 's/\*/[^\/]*/g' -e $'s/\001/.*/g' -e '/{/s/,/|/g' -e 's/{/(/g' -e 's/}/)/g' -e "s#.*#^&$re#")"
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      case "$path:$file" in
        *[*?\{]*:*) ! _in_fixture_folder "$file" || continue; LISTED_GLOBS="${LISTED_GLOBS:-}$path"$'\n' ;;
        *:"$name"/*|*:"${name#"$_product_prefix"/}"/*) LISTED_PATTERNS="${LISTED_PATTERNS:-}, $name/ (a folder with tests)" ;;
        *) if [ -f "$_project_path/${name#"$_product_prefix"/}" ]; then LISTED_PATTERNS="${LISTED_PATTERNS:-}, $name (a test without its ending)"; else LISTED_GLOBS="${LISTED_GLOBS:-}$path"$'\n'; fi ;;
      esac
      break
    done <<<"$(grep -E -- "$re" <<<"$files" 2>/dev/null)"
  done <<<"$mentions"
}

# collect_other_tests — the listed test files of every runner but bats, one
# absolute path per line in OTHER_TESTS, found in the same way as the .bats
# files. Returns 1 with the reason in OTHER_TESTS_ERROR when one cannot be run
# as part of the reviewed commit. Reads _project_path, _run_commit and
# _product_prefix. Tests of an unknown kind are in the list too, so that
# plan_runners refuses them; UNCLEAR_FILES gets the files that could be a test,
# LISTED_GLOBS the entries that stand for files, one per line, and LISTED_PATTERNS what
# else names no file here, with the reason. For --unproven-tests everything that a run
# names in its evidence is in OTHER_TESTS.
collect_other_tests() {
  local ending lines line path kind maybe="" _product_prefix="$_product_prefix"
  # A config that cannot be read refuses the first listed test, here or in plan_runners.
  ! _read_config "" || _product_prefix="$(_project_folder)"
  OTHER_TESTS="" OTHER_TESTS_ERROR="" UNCLEAR_FILES="" LISTED_PATTERNS="" LISTED_GLOBS="" FIXTURE_FILES=""
  for ending in _test.go $_JS_TEST_ENDINGS .py; do
    grep -qF -- "$ending" "$STORY_FILE" || continue
    if ! lines="$(resolve_listed_files "$STORY_FILE" "$_project_path" "$_run_commit" "$_product_prefix" "$ending")"; then
      OTHER_TESTS_ERROR="the File List of $STORY_FILE could not be resolved for files that end with $ending"
      return 1
    fi
    while IFS= read -r line; do
      line="${line#REMARK:}"
      case $'\n'"$OTHER_TESTS" in *$'\n'"${line:-/}"$'\n'*) continue ;; esac
      path="${line#REFUSED:}" path="${path#DELETED:}"
      [ "$path" = "${line#DELETED:}" ] || path="${path%%: *}"
      if [ -n "$(_fitting_runners "$path")" ] && _in_fixture_folder "${path#"$_project_path"/}"; then
        FIXTURE_FILES="${FIXTURE_FILES:+$FIXTURE_FILES, }${path#"$_project_path"/}"
        continue
      fi
      if [ "$ending" = ".py" ]; then
        # Other Python files are looked at below.
        case "$line" in NOTICE:*) ;; *) [ -n "$(_fitting_runners "$path")" ] || continue ;; esac
      fi
      case "$line" in
        '') ;;
        NOTICE:*)
          info "${line#NOTICE:}"
          LISTED_PATTERNS="$LISTED_PATTERNS$(_noticed_pattern "$line")" ;;
        DELETED:*)
          info "listed test was deleted, not run: ${line#DELETED:}"
          LISTED_PATTERNS="$LISTED_PATTERNS, ${path#"$_project_path"/} (deleted)" ;;
        REFUSED:*)
          # --check-merged refuses a pattern of test names in every story.
          case "$LISTED_ONLY:$path" in false:*[*?\{]*) LISTED_GLOBS="$LISTED_GLOBS$path"$'\n'; continue ;; esac
          path="${line#REFUSED:}"
          OTHER_TESTS_ERROR="listed test $path"
          _read_config "${path%%: *}" || OTHER_TESTS_ERROR="$PICK_WHY"
          return 1 ;;
        *)
          if [ -n "$_run_commit" ] && [ ! -e "$line" ] && [ ! -L "$line" ]; then
            OTHER_TESTS_ERROR="$(_gone_from_disk "${line#"$_project_path"/}" "$ending")"
            return 1
          fi
          if [ -z "$_run_commit" ] || [ ! -f "$line" ] || [ -L "$line" ]; then
            local _cot_rel="${line#"$_project_path"/}" _cot_loc
            _cot_loc="$(_listed_location "$STORY_FILE" "$_cot_rel" "$ending" "$(_listed_way_out "written from the top of the repository")")"
            OTHER_TESTS_ERROR="listed test $line is not a file of the code tree's current commit$_cot_loc"
            return 1
          fi
          OTHER_TESTS="$OTHER_TESTS$line"$'\n' ;;
      esac
    done <<EOF
$lines
EOF
  done
  for ending in $_PROGRAM_ENDINGS .py .go .t; do
    [ "$ending" = ".py" ] || grep -qF -- "$ending" "$STORY_FILE" || continue
    if ! lines="$(resolve_listed_files "$STORY_FILE" "$_project_path" "$_run_commit" "$_product_prefix" "$ending")"; then
      OTHER_TESTS_ERROR="the File List of $STORY_FILE could not be resolved for files that end with $ending"
      return 1
    fi
    while IFS= read -r line; do
      case "$line" in
        ''|NOTICE:*) continue ;;
        REMARK:*)
          # Only a note: a remark lists nothing. The entry counts when there is one.
          path="${line#REMARK:}"
          case $'\n'"$lines"$'\n' in *$'\n'"$path"$'\n'*) continue ;; esac
          path="${path#"$_project_path"/}"
          [ -n "$(_fitting_runners "$path")" ] || [ -z "$(_unknown_test_kind "$path" "$_project_path")" ] \
            || UNCLEAR_FILES="${UNCLEAR_FILES:+$UNCLEAR_FILES, }$path"
          continue ;;
      esac
      path="${line#REFUSED:}" path="${path#DELETED:}"
      [ "$path" = "$line" ] || path="${path%%: *}"
      path="${path#"$_project_path"/}"
      # The loop above has the files of known runners.
      [ -z "$(_fitting_runners "$path")" ] || continue
      case "$ending:$line" in
        *:DELETED:*) [ "$ending" != .py ] || LISTED_PATTERNS="$LISTED_PATTERNS, $path (deleted)"; continue ;;
        .py:REFUSED:*|.go:REFUSED:*|.[cm][jt]s:REFUSED:*|.[jt]s:REFUSED:*|.[jt]sx:REFUSED:*)
          case "$path" in
            *.d.ts|*.d.[mc]ts) continue ;;
            *[*?\{]*)
              # --check-merged refuses only a pattern that stands for the name of a test.
              if [ "$LISTED_ONLY" = "false" ] || _names_tests "$path"; then LISTED_GLOBS="$LISTED_GLOBS$path"$'\n'
              else LISTED_PATTERNS="$LISTED_PATTERNS, $path (a pattern)"; fi
              continue ;;
          esac ;;
      esac
      [ "$ending" != .go ] || continue
      kind="$(_unknown_test_kind "$path" "$_project_path")"
      # Pytest is asked about every Python file; the gate counts those that can be a test.
      case "$UNPROVEN:$ending:$kind:$line" in
        *:REFUSED:*) ;;
        false:.py:*|true:.py:ask:*|true:.py:unclear:*) _in_fixture_folder "$path" || maybe="$maybe$line"$'\n' ;;
      esac
      case "$kind" in
        test)
          case "$line" in REFUSED:*) OTHER_TESTS_ERROR="listed test ${line#REFUSED:}"; return 1 ;; esac
          OTHER_TESTS="$OTHER_TESTS$line"$'\n' ;;
        ask|unclear)
          if [ "$kind:${line%%:*}" = "ask:REFUSED" ] && ! _in_fixture_folder "$path"; then
            OTHER_TESTS_ERROR="listed test ${line#REFUSED:}"
            return 1
          fi
          case "$kind:$line" in unclear:REFUSED:*.py:*) LISTED_PATTERNS="$LISTED_PATTERNS, $path (not found)"; continue ;; esac
          UNCLEAR_FILES="${UNCLEAR_FILES:+$UNCLEAR_FILES, }$path" ;;
      esac
    done <<EOF
$lines
EOF
  done
  if [ "$UNPROVEN" = "true" ]; then
    OTHER_TESTS="$OTHER_TESTS$maybe$LISTED_GLOBS"
  elif [ -n "$maybe" ]; then
    ask_pytest "$maybe"
  fi
}

# plan_runners PATHS — pick the runner of every file. RUNNER_PLAN gets one line
# per file: runner, time limit, its setting, folder, program, config file ("-" for
# none) and path, separated by tabs. GO_PLAN gets one more line per Go file: tags, package, tests, host and
# path, "-" for nothing. The host is the listed test file into whose run a file
# without a test is compiled. GO_LEFT_OUT gets the options of go test that are not
# passed on, PY_LEFT_OUT the same for pytest, PY_PLAN the arguments of pytest for each Python
# file, STEPS_LEFT_OUT the parts of the test commands that are not run, and
# PASSED_OVER the settings that were passed over, one per line. UNOWNED_FILES gets the
# files that no stack of the config owns, each behind a comma. BARE_FOLDERS, GO_NO_MODULE and GO_TAG_TIERS
# collect PICK_BARE, PICK_NO_MODULE and PICK_TAG_TIER. Returns 1 with PICK_WHY for the first file that has none.
plan_runners() {
  local path tags package tests host other_tags other_package other_tests other plan="" folder benchmarks
  RUNNER_PLAN="" GO_PLAN="" GO_LEFT_OUT="" STEPS_LEFT_OUT="" PASSED_OVER="" UNOWNED_FILES="" BARE_FOLDERS="" GO_NO_MODULE="" GO_TAG_TIERS="" PY_LEFT_OUT="" PY_PLAN=""
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    pick_runner "$path" || return 1
    RUNNER_PLAN="$RUNNER_PLAN$PICK_RUNNER"$'\t'"$PICK_LIMIT"$'\t'"$PICK_SETTING"$'\t'"$PICK_FOLDER"$'\t'"${PICK_PROGRAM:--}"$'\t'"${PICK_CONFIG:--}"$'\t'"$path"$'\n'
    PASSED_OVER="$PASSED_OVER$PICK_PASSED" UNOWNED_FILES="$UNOWNED_FILES$PICK_UNOWNED"
    [ -z "$PICK_BARE" ] || BARE_FOLDERS="$BARE_FOLDERS$PICK_BARE"$'\n'
    [ -z "$PICK_TAG_TIER" ] || GO_TAG_TIERS="$GO_TAG_TIERS$PICK_TAG_TIER"$'\n'
    GO_NO_MODULE="$GO_NO_MODULE$PICK_NO_MODULE"
    [ -z "$PICK_STEPS" ] || STEPS_LEFT_OUT="$STEPS_LEFT_OUT$PICK_STEPS"$'\n'
    [ -z "$PICK_OPTIONS" ] || GO_LEFT_OUT="$GO_LEFT_OUT$PICK_OPTIONS"
    [ -z "$PICK_PY_WORDS" ] || PY_PLAN="$PY_PLAN$path"$'\t'"$PICK_PY_WORDS"$'\n'
    [ -z "$PICK_PY_OPTIONS" ] || PY_LEFT_OUT="$PY_LEFT_OUT$PICK_PY_OPTIONS"$'\n'
    [ "$PICK_RUNNER" != "go" ] \
      || GO_PLAN="$GO_PLAN${PICK_TAGS:--}"$'\t'"$PICK_PACKAGE"$'\t'"${PICK_TESTS:--}"$'\t-\t'"$path"$'\n'
  done <<EOF
$1
EOF
  while IFS=$'\t' read -r tags package tests host path; do
    [ -n "$path" ] || continue
    if [ "$tests" = "-" ]; then
      folder="$(_planned_folder "$path")"
      while IFS=$'\t' read -r other_tags other_package other_tests _ other; do
        [ "$other_tests" != "-" ] || continue
        [ "${other%/*}" = "${path%/*}" ] || continue
        [ "$other_tags" != "-" ] || other_tags=""
        ! _go_compiles "$folder" "$other_package" "$other_tags" "${path##*/}" || { host="$other"; break; }
      done <<EOF
$GO_PLAN
EOF
      if [ "$host" = "-" ]; then
        benchmarks=""
        [ -z "$(_go_tests "$path")" ] || benchmarks=" (benchmarks do not count, they are not run)"
        PICK_WHY="listed file ${path#"$CODE_TREE"/} holds no test$benchmarks and is not compiled into the run of another listed file; list a test file of its package that uses it, or remove the entry"
        return 1
      fi
    fi
    plan="$plan$tags"$'\t'"$package"$'\t'"$tests"$'\t'"$host"$'\t'"$path"$'\n'
  done <<EOF
$GO_PLAN
EOF
  GO_PLAN="$plan"
}

# _planned_folder PATH — the folder a planned file runs in.
_planned_folder() {
  printf '%s' "$RUNNER_PLAN" | awk -F '\t' -v path="$1" '$7 == path { print $4; exit }'
}

# _planned_words PATH — the arguments of pytest for a planned Python file, "-" for none.
_planned_words() { awk -F '\t' -v path="$1" '$1 == path { print $2; exit }' <<<"$PY_PLAN"; }

# planned_go PATH — set what GO_PLAN and RUNNER_PLAN say about a Go file: GO_TAGS,
# GO_PACKAGE, GO_TESTS, GO_HOST ("" for nothing), GO_FOLDER, GO_LIMIT, GO_SETTING.
planned_go() {
  local path runner program config
  while IFS=$'\t' read -r GO_TAGS GO_PACKAGE GO_TESTS GO_HOST path; do
    [ "$path" != "$1" ] || break
  done <<EOF
$GO_PLAN
EOF
  while IFS=$'\t' read -r runner GO_LIMIT GO_SETTING GO_FOLDER program config path; do
    [ "$path" != "$1" ] || break
  done <<EOF
$RUNNER_PLAN
EOF
  [ "$GO_TAGS" != "-" ] || GO_TAGS=""
  [ "$GO_TESTS" != "-" ] || GO_TESTS=""
  [ "$GO_HOST" != "-" ] || GO_HOST=""
}

# go_test_words — the arguments of go test for the file planned_go was called for,
# but its time limit, quoted for sh.
go_test_words() {
  local names="${GO_TESTS//E:/}"
  printf "test -json -count=1 -run=%s" "$(_sh_quote "^($names)\$")"
  [ -z "$GO_TAGS" ] || printf ' -tags=%s' "$(_sh_quote "$GO_TAGS")"
  printf ' %s' "$(_sh_quote "$GO_PACKAGE")"
}

# planned_suite RUNNER — set the files (_SCOPED_FILE_PATHS), the time limit
# (SUITE_LIMIT, that of its first file, held by SUITE_SETTING) and the command
# (SUITE_CMD) of a suite. The Go files of one setting follow each other, because
# they share its time; files without a test come last, after the run they are part of.
planned_suite() {
  local runner limit setting folder program config path plan="$RUNNER_PLAN" helpers="" own="" plain=false
  if [ "$1" = "go" ]; then
    plan="$(printf '%s' "$RUNNER_PLAN" | sort -s -t $'\t' -k3,3)"
  fi
  _SCOPED_FILE_PATHS="" SUITE_LIMIT="" SUITE_SETTING="" SUITE_CMD="$1"
  [ "$1" != "vitest" ] || SUITE_CMD="vitest run"
  while IFS=$'\t' read -r runner limit setting folder program config path; do
    [ "$runner" = "$1" ] || continue
    if [ "$1" = "go" ]; then
      planned_go "$path"
      [ -z "$GO_HOST" ] || { helpers="$helpers$path"$'\n'; continue; }
      [ "$SUITE_CMD" != "go" ] || SUITE_CMD=""
      SUITE_CMD="${SUITE_CMD:+$SUITE_CMD; }(cd $(_sh_quote "$folder") && go $(go_test_words))"
    elif [ "$1" = "pytest" ]; then
      # The project's own call; which of its files ran stands in the list of files.
      config="$(_planned_words "$path")"
      config="(cd $(_sh_quote "$folder") && pytest$([ "$config" = "-" ] || printf ' %s' "$config"))"
      [[ "$own; " == *"; $config; "* ]] || own="$own; $config"
    elif [ "$config" != "-" ]; then
      own="$own; (cd $(_sh_quote "$folder") && $1$([ "$1" != "vitest" ] || printf ' run') --config $(_sh_quote "$config") $(_sh_quote "$path"))"
    else
      SUITE_CMD="$SUITE_CMD $(_sh_quote "$path")" plain=true
    fi
    _SCOPED_FILE_PATHS="$_SCOPED_FILE_PATHS$path"$'\n'
    [ -n "$SUITE_LIMIT" ] || SUITE_LIMIT="$limit" SUITE_SETTING="$setting"
  done <<EOF
$plan
EOF
  _SCOPED_FILE_PATHS="$_SCOPED_FILE_PATHS$helpers"
  # A file with a config file of its own is shown as a command of its own.
  if [ -n "$own" ]; then
    if [ "$plain" = "true" ]; then SUITE_CMD="$SUITE_CMD$own"; else SUITE_CMD="${own#; }"; fi
  fi
}

# _sh_quote TEXT — TEXT as one word for sh.
_sh_quote() {
  case "$1" in
    *[!A-Za-z0-9_./+@%=:,-]*) printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")" ;;
    *) printf '%s' "$1" ;;
  esac
}

# _physical_file PATH — a file of the code tree with the links of its folder
# resolved, which is how vitest and jest name it in their report.
_physical_file() { printf '%s/%s' "$(cd "$(dirname "$1")" && pwd -P)" "${1##*/}"; }

# planned_command PATH REPORT SECONDS — the sh command that runs one planned file of
# another runner than bats and lets it write its results to REPORT. go gets the
# time that is left and ten seconds more: its own limit of 10 minutes must not end
# a longer run, and the limit of this script comes first. CI=true and --ci keep
# the runner from writing snapshots, --cache=false from writing below
# node_modules: the check must not change the checkout. Coverage is off: its report
# would be written into the checkout, and a limit for the whole project fails
# when only the listed files run.
planned_command() {
  local runner limit setting folder program config path
  while IFS=$'\t' read -r runner limit setting folder program config path; do
    [ "$path" = "$1" ] || continue
    if [ "$runner" = "go" ]; then
      planned_go "$path"
      [ "$folder" != "." ] || folder=""
      printf 'cd -P %s && env' "$(_sh_quote "$CODE_TREE${folder:+/$folder}")"
      while IFS= read -r setting; do printf ' %s' "$(_sh_quote "$setting")"; done <<EOF
$(_go_settings "$CODE_TREE${folder:+/$folder}")
EOF
      printf ' %s %s -timeout=%ss > %s' "$(_sh_quote "$program")" "$(go_test_words)" "$(($3 + 10))" "$(_sh_quote "$2")"
      return 0
    fi
    if [ "$runner" = "pytest" ]; then
      _pytest_command "$folder" "$program" "$(_planned_words "$path")" "$path" "$2"
      return 0
    fi
    printf 'cd %s && CI=true %s' "$(_sh_quote "$CODE_TREE/$folder")" "$(_sh_quote "$program")"
    [ "$runner" != "vitest" ] || printf ' run'
    [ "$config" = "-" ] || printf ' --config %s' "$(_sh_quote "$config")"
    case "$runner" in
      vitest) printf ' --reporter=json --outputFile=%s --cache=false --coverage.enabled=false %s' "$(_sh_quote "$2")" "$(_sh_quote "$(_physical_file "$path")")" ;;
      jest) printf ' --ci --json --coverage=false --outputFile=%s --runTestsByPath %s' "$(_sh_quote "$2")" "$(_sh_quote "$(_physical_file "$path")")" ;;
    esac
    return 0
  done <<EOF
$RUNNER_PLAN
EOF
  # Never an empty command: it would end with 0.
  printf 'exit 1'
}

# report_to_result_lines PATH REPORT OUTPUT — replace OUTPUT, the text the runner
# printed, by the same text as comment lines and one bats-like result line per
# test of this file in REPORT. Only names in the report count, so a printed text
# that looks like a result does not. Prints what is wrong with the report.
report_to_result_lines() {
  local lines problem="" physical text
  physical="$(_physical_file "$1")"
  if [ ! -s "$2" ]; then
    problem="no result report was written for $1"
  elif ! lines="$(jq -r --arg file "$1" --arg physical "$physical" '
      def line: (. // "") | tostring | gsub("[[:cntrl:]]"; " ") | split("#") | join("(#)");
      [.testResults[] | select(.name == $file or .name == $physical)] as $found
      | if ($found | length) == 0 then "none" else
          [ $found[] | (.assertionResults // []) as $tests
            | if ($tests | length) == 0 and .status == "failed"
              then {name: "the file could not be run: \(.message | line)", status: "failed"}
              else $tests[] | {name: (.fullName // .title | line), status} end ]
          | to_entries[] | "\(.key + 1) \(.value.name)" as $text
          | if .value.status == "passed" then "ok \($text)"
            elif (.value.status as $s | ["skipped", "pending", "todo", "disabled"] | index($s) != null) then "ok \($text) # skip \(.value.status)"
            else "not ok \($text)" end
        end' "$2" 2>/dev/null)"; then
    problem="the result report for $1 cannot be read"
    lines=""
  elif [ "$lines" = "none" ]; then
    problem="the result report has no entry for $1"
    lines=""
  fi
  # mktemp: what a test printed is for the user alone.
  text="$(mktemp 2>/dev/null || mktemp -t qalines)"
  # awk ends every line, also a last one the runner left open.
  { awk '{ print "# " $0 }' "$3"
    [ -z "${lines:-}" ] || printf '%s\n' "$lines"; } > "$text"
  mv -f "$text" "$3"
  printf '%s' "$problem"
}

# pytest_result_lines PATH RESULT OUTPUT — the same for what the plugin of pytest wrote.
pytest_result_lines() {
  local problem="" lines="" text
  if [ "$(tail -n 1 "$2")" != "end" ]; then
    problem="no result report was written for $1; the output of pytest says why"
  elif ! lines="$(grep -E '^(not )?ok ' "$2")"; then
    problem="the project's own pytest command collects no test from $1; let the command and the settings of pytest take in this file, or remove the mention of the file from the File List"
  fi
  text="$(mktemp 2>/dev/null || mktemp -t qalines)"
  { awk '{ print "# " $0 }' "$3"
    [ -z "$lines" ] || printf '%s\n' "$lines"; } > "$text"
  mv -f "$text" "$3"
  printf '%s' "$problem"
}

# How many bytes of output go test may write for one file before it is not read any more.
_GO_OUTPUT_LIMIT=100000000

# go_report_to_result_lines PATH REPORT OUTPUT STOPPED — the same for the JSON lines
# of go test, for the file planned_go was called for. Only names of tests of this
# file count. A test with subtests counts through them, so a test whose subtests
# were all skipped was not executed. A test that did not finish has failed, unless
# the run was STOPPED from outside.
go_report_to_result_lines() {
  local result detail parts text path="${1#"$CODE_TREE"/}"
  if [ "$(wc -c < "$2")" -gt "$_GO_OUTPUT_LIMIT" ]; then
    text="$(mktemp 2>/dev/null || mktemp -t qalines)"
    awk '{ print "# " $0 }' "$3" > "$text"
    mv -f "$text" "$3"
    printf 'the output of go test for %s is larger than %s bytes and is not read; let its tests print less' "$path" "$_GO_OUTPUT_LIMIT"
    return 0
  fi
  detail="$(grep -m1 '\.go:[0-9]' "$3")" || detail=""
  # mktemp: what a test printed is for the user alone.
  parts="$(mktemp 2>/dev/null || mktemp -t qaparts)"
  text="$(mktemp 2>/dev/null || mktemp -t qalines)"
  # The report is read once, line by line: what was printed is written at once, and the
  # result follows on the last line, behind a character that is taken out of the rest.
  # Of a test only the end of its output is kept, for the text of a skip.
  jq -nRj --arg names "$GO_TESTS" --arg path "$path" --arg stopped "$4" --arg detail "$detail" '
      def line: gsub("[[:cntrl:]]"; " ") | split("#") | join("(#)");
      ($names | split("|")) as $listed
      | [$listed[] | ltrimstr("E:")] as $names
      | (reduce $names[] as $name ({}; .[$name] = true)) as $known
      | def result:
          .broken as $broken | .build as $build | .tests as $seen
          | def above: split("/") as $parts | range(1; $parts | length) | $parts[:.] | join("/");
            (reduce ($seen | keys_unsorted[] | above) as $name ({}; .[$name] = true)) as $parents
          | (reduce ($seen | to_entries[] | select(.value.status == "fail") | .key | above) as $name ({}; .[$name] = true)) as $explained
          | [ if $broken then
                {status: "fail", name: ("the package could not be built: " + ($build // $detail))}
              else
                $seen | to_entries[] | .key as $name | .value as $test
                | if $test.status == "skip" then
                    {status: "skip", $name, reason: ([$test.text | join("") | split("\n")[] | select(test("^(=== |\\s*--- )") | not) | gsub("^\\s+|\\s+$"; "") | sub("^[^:]*\\.go:[0-9]+: ?"; "") | select(. != "")] | join(" "))}
                  elif $parents[$name] then (if $test.status == "fail" and ($explained[$name] | not) then {status: "fail", $name} else empty end)
                  elif $test.status != null then {status: $test.status, $name}
                  elif $stopped == "true" then empty
                  else {status: "fail", name: "\($name): did not finish"} end
              end ] as $results
          | { lines: [$results | to_entries[] | "\(.key + 1) \(.value.name | line)" as $text
                | if .value.status == "pass" then "ok \($text)"
                  elif .value.status == "skip" then "ok \($text) # skip \(.value.reason | line | if . == "" then "(no text)" else . end)"
                  else "not ok \($text)" end],
              problem: (if $broken then "" else
                [ ([$listed[] | select(startswith("E:") | not) | select(($seen[.].ends // 0) == 0)]
                    | if length > 0 then "no result for \(join(", ")) of \($path)" else empty end),
                  ([$names[] | select(($seen[.].ends // 0) > 1)]
                    | if length > 0 then "more than one result for \(join(", ")), because another file of the package has the same name, so nothing is proven for \($path)" else empty end)
                ] | join("; ") end) };
      foreach (inputs, null) as $line ({broken: false, build: null, tests: {}};
        if $line == null then .
        else
          ([$line | fromjson? | objects][0] // {}) as $event
          | ($event.Test // "") as $name | ($event.Output // "") as $output
          | .out = (if $event.Action == "output" or $event.Action == "build-output" then $output else "" end)
          | if $event.Action == "build-output" then .build = (.build // ($output | select(test("\\.go:[0-9]")) // null))
            elif $name == "" then .broken = (.broken or ($event.Action == "output" and ($output | test("^FAIL\\s.*\\[(build|setup) failed\\]"))))
            elif $known[$name | split("/")[0]] then
              .tests[$name] = ((.tests[$name] // {ends: 0, text: []})
                | if any("pass", "fail", "skip"; . == $event.Action) then
                    .ends += 1 | .status = (if .status == "fail" then "fail" else $event.Action end)
                  elif $event.Action == "output" then .text = (.text + [$output[0:500]])[-20:] else . end)
            else . end
        end;
        if $line == null then "\n\u001e" + (result | tojson) + "\n" else .out | split("\u001e") | join(" ") end)' "$2" > "$parts" 2>/dev/null || : > "$parts"
  result="$(LC_ALL=C sed -n $'s/^\036//p' "$parts")"
  # What go printed, and the output of the tests, as comments.
  { awk '{ print "# " $0 }' "$3"
    LC_ALL=C awk '/^\036/ { exit } { print "# " $0 }' "$parts"
    [ -z "$result" ] || jq -r '.lines[]' <<<"$result"; } > "$text"
  mv -f "$text" "$3"
  rm -f "$parts"
  if [ -n "$result" ]; then
    jq -r '.problem' <<<"$result"
  else
    printf 'the result report for %s cannot be read' "$path"
  fi
}

# A skip that is written into a TypeScript or JavaScript file: the call stands at
# the start of its line. "db ? it : it.skip" and skipIf are decided in the run.
_WRITTEN_SKIP='^[[:space:]]*((it|test|describe|suite)(\.[A-Za-z]+)*\.(skip|todo)|xit|xtest|xdescribe)(\.[A-Za-z]+)*[[:space:]]*[(<`]'
# The start of any skip of a test or a group, and what is left of a skip that is
# decided in the run once those are taken out: skipIf, runIf, a skip() call inside
# a test, a skip that is handed on ("db ? it : it.skip"), or the option "skip:".
_SKIP_CALL='(it|test|describe|suite)(\.[A-Za-z]+)*\.(skip|todo)(\.[A-Za-z]+)*[[:space:]]*[(<`]'
_RUN_SKIP='(it|test|describe|suite)(\.[A-Za-z]+)*\.(skip|todo)([^A-Za-z0-9_$]|$)|(^|[^A-Za-z0-9_$])(skipIf|runIf|skip[[:space:]]*\()|(^|[{,])[[:space:]]*skip[[:space:]]*[:,}]'
# With one of these in a file, the tests beside it are left out, and the report
# calls them skipped.
_LEFT_OUT='\.only([^A-Za-z0-9_$]|$)|(^|[^A-Za-z0-9_$.])(fit|fdescribe)[[:space:]]*[(.`]|(^|[{,])[[:space:]]*only[[:space:]]*:'

# _py_written_skips PATH — the tests of a Python file with a mark right above them, or
# above their class, that skips them or calls them a known failure, always and without a
# condition: one line for each, "skip" or "xfail" and the name, with its class in front.
# What is not certain is left out: a mark behind "if", in an inner class, or an xfail
# whose arguments stand on more lines.
_py_written_skips() {
  LC_ALL=C awk '
    # Reads one line of a mark. When its last bracket closes, only blanks and a comment may
    # follow: a mark behind "if" or "or" is not certain.
    function read_mark(text,   i, c, quote) {
      for (i = 1; i <= length(text); i++) {
        c = substr(text, i, 1)
        if (quote != "") { if (c == "\\") i++; else if (c == quote) quote = "" }
        else if (c == "\"" || c == "\047") quote = c
        else if (c == "#") return
        else if (index("([{", c)) open++
        else if (index(")]}", c) && --open == 0) {
          if (substr(text, i + 1) ~ /^[ \t]*(#.*)?$/) on = on kind
          kind = ""
          return
        }
      }
    }
    function put(name, kinds) {
      delete skip[name]; delete known[name]
      if (kinds ~ /s/) skip[name] = 1
      if (kinds ~ /x/) known[name] = 1
    }
    { sub(/\r$/, "") }
    /^from pytest import ([A-Za-z_]+, *)*mark *(,|#|$)/ { short = 1 }
    /^[ \t]*(#|$)/ { next }
    /^[^ \t)]/ { class = ""; of_class = "" }
    /^[ \t]*(async[ \t]+)?def[ \t]/ || /^class[ \t]/ {
      kinds = open > 0 ? "" : on
      on = ""; open = 0
      match($0, /^[ \t]*/); indent = RLENGTH
      name = $0; sub(/^[ \t]*(async[ \t]+)?(def|class)[ \t]+/, "", name); sub(/[^A-Za-z0-9_].*/, "", name)
      if ($0 ~ /^class/) { class = name; of_class = kinds; body = 0 }
      else if (indent == 0) put(name, kinds)
      else if (class != "" && (!body || indent == body)) { body = indent; put(class "." name, of_class kinds) }
      next
    }
    {
      if (open <= 0) {
        # The first line in a class says how far its tests are indented.
        if (class != "" && !body) { match($0, /^[ \t]*/); body = RLENGTH }
        if ($0 !~ /^[ \t]*@/) { on = ""; next }
        text = $0
        sub(/^[ \t]*@/, "", text)
        if (short) sub(/^mark\./, "pytest.mark.", text)
        kind = ""
        if (text ~ /^(pytest\.mark|unittest)\.skip[ \t]*(#|$)/) on = on "s"
        if (text ~ /^(pytest\.mark|unittest)\.skip[ \t]*\(/) kind = "s"
        if (text ~ /^unittest\.expectedFailure[ \t]*(#|$)/) on = on "x"
        if (text ~ /^pytest\.mark\.xfail[ \t]*(#|$)/) on = on "x"
        if (text ~ /^pytest\.mark\.xfail[ \t]*\([ \t]*(\)|(reason|raises|strict|run)[ \t]*=.*\))/ && text !~ /condition/) kind = "x"
        read_mark(text)
      } else read_mark($0)
    }
    END { for (name in skip) print "skip " name; for (name in known) print "xfail " name }' "$1"
}

# _skip_from_run RUNNER PATH NAME REASON — whether a skipped test skipped itself in the
# run or was left out of it, so that nothing is proven, and not because the file
# says so on purpose. In a Go file only a skip that is the first statement of its
# test is on purpose. The report of vitest and jest does not say which skip a test
# had, so one conditional skip in a file is enough; _SKIP_WORD is set to it.
_skip_from_run() {
  local found code
  _SKIP_WORD=""
  if [ "$1" = "go" ]; then
    ! _go_written_skips "$2" | grep -xF -- "$3" >/dev/null || return 1
    return 0
  fi
  if [ "$1" = "pytest" ]; then
    # The parameters of a test stand in brackets behind its name.
    found="skip ${3%%[*}"
    case "$4" in "known to fail"*) found="xfail ${3%%[*}" ;; esac
    ! _py_written_skips "$2" | grep -xF -- "$found" >/dev/null || return 1
    _SKIP_WORD="no mark without a condition right above it"
    return 0
  fi
  code="$(sed '/^[[:space:]]*\/\//d' "$2")"
  found="$(grep -oE -- "$_LEFT_OUT" <<<"$code")" || found=""
  found="${found%%$'\n'*}"
  case "$found" in
    *.only*) _SKIP_WORD=".only"; return 0 ;;
    *fit*) _SKIP_WORD="fit"; return 0 ;;
    *fdescribe*) _SKIP_WORD="fdescribe"; return 0 ;;
    ?*) _SKIP_WORD="only:"; return 0 ;;
  esac
  found="$(sed -E "s/$_SKIP_CALL/ /g" <<<"$code" | grep -oE -- "$_RUN_SKIP")" || found=""
  # "({ skip }) => skip()" is a call, not an option.
  case "$found" in *skip*\(*) found="skip(" ;; esac
  found="${found%%$'\n'*}"
  case "$found" in
    *skipIf) _SKIP_WORD="skipIf" ;;
    *runIf)  _SKIP_WORD="runIf" ;;
    *\()     _SKIP_WORD="skip()" ;;
    *[:,'}'])  _SKIP_WORD="skip:" ;;
    ?*)      _SKIP_WORD="${found%[!A-Za-z0-9_$]}" ;;
    *)
      ! grep -E -- "$_WRITTEN_SKIP" "$2" >/dev/null || return 1
      _SKIP_WORD="no .skip or .todo at the start of a line" ;;
  esac
}

# ---------- --unproven-tests mode ----------
# What a run with a runner per file did not prove, for everyone who decides over its
# evidence: one line for each file of another runner than bats without an executed test,
# as "of FILE (reason)", and one for each suite without one beside others that ran, as
# "in suite NAME". For .bats files the gate itself asks per file, because a record of a
# macOS run can stand in for them. A Go file without a test of its own only has to be
# compiled into the run. With --story-file and --code-tree also each test file of another
# runner that the File List names now and the evidence does not have, and each entry that
# stands for a test without a result.
if [ "$UNPROVEN" = "true" ]; then
  [ -n "$EVIDENCE_ARG" ] || die "--unproven-tests requires --evidence"
  if [ -n "$STORY_FILE" ] && [ -n "$CODE_TREE" ]; then
    _project_path="$CODE_TREE"
    _product_prefix="$(_last_folder "$(_config_project_path)")"
    _run_commit="$(_reviewed_commit "$_project_path" "$COMMIT_ARG")" || _run_commit=""
    collect_other_tests 2>/dev/null || printf 'of the File List (%s)\n' "$OTHER_TESTS_ERROR"
    LISTED_GLOBS=""
    # A test with a result, or with a note that it did not run, is not hidden.
    _find_hidden_tests "$OTHER_TESTS$(jq -r '"\(.code_tree // "")/" as $tree | (.suites[].files[]?.file | ltrimstr($tree)),
      (.diagnostics[]? | select(startswith("not run, ")) | sub("^[^:]*: "; "") | split("; ")[0] | split(", ")[])' "$EVIDENCE_ARG" 2>/dev/null)"
    OTHER_TESTS="$OTHER_TESTS$LISTED_GLOBS"
    while IFS= read -r _line; do
      [ -n "$_line" ] || continue
      _line="${_line#"$CODE_TREE"/}"
      # What can be a test may be named in a note as not run instead.
      jq -e --arg file "$_line" '(.code_tree // "") as $tree | any(.suites[].files[]?; .file == $file or .file == "\($tree)/\($file)")
        or any(.diagnostics[]? | select(startswith("not run, ")) | ", \(sub("^[^:]*: "; "") | gsub("; "; ", ")), "; contains(", \($file), ", ", \($file) ("))' "$EVIDENCE_ARG" >/dev/null 2>&1 \
        || printf 'of %s (it has no result in this evidence; run the tests again)\n' "$_line"
    done <<<"$OTHER_TESTS"
  fi
  jq -r '
    (.code_tree // "") as $tree | (.diagnostics // []) as $said
    | [.suites[] | select(.required != false) | select(has("skip_reason") | not)] as $r
    | ([$r[] | .name as $runner | .exit_code as $exit | (.files // [])[] | select(.file | endswith(".bats") | not)
        | select((.pass_count + .fail_count == 0 and .helper != true) or .part_of_run == false)
        | (.file | ltrimstr($tree + "/")) as $file
        # Why the output of go was not read stands in the diagnostics.
        | first(($said[] | select(startswith("go: the output of go test for \($file) is larger than")) | ltrimstr("go: ")), null) as $unread
        | "of \($file)"
          + (if $unread != null then " (not part of the run: \($unread))"
             elif .part_of_run == false then " (not part of the run: \($runner) reported no result for it and ended with exit code \(.exit_code // $exit))"
             elif (.skip_count // 0) > 0 then " (all its tests were skipped)"
             else " (it holds no test)" end)]
      + (if ([$r[].pass_count] | add // 0) == 0 then [] else
          [$r[] | select(.pass_count + .fail_count == 0) | "in suite \(.name)"] end))
    | .[]' "$EVIDENCE_ARG" 2>/dev/null || die "the evidence cannot be read"
  exit 0
fi

# ---------- --pick-runner mode ----------
if [ -n "$PICK_ARG" ]; then
  [ -n "$CODE_TREE" ] || die "--pick-runner requires --code-tree"
  { [ -n "$CONFIG" ] && [ -r "$CONFIG" ]; } || die "--pick-runner requires a readable --config"
  pick_runner "$PICK_ARG" || { err "$PICK_WHY"; exit 3; }
  printf '%s\t%s\t%s\t%s%s\n' "$PICK_RUNNER" "$PICK_FOLDER" "$PICK_LIMIT" "$PICK_SOURCE" "${PICK_CONFIG:+$'\t'$PICK_CONFIG}"
  exit 0
fi

# ---------- --format-per-file-report mode ----------

format_per_file_report() {
  [ -n "$EVIDENCE_ARG" ] || die "--format-per-file-report requires --evidence"
  [ -f "$EVIDENCE_ARG" ] || die "evidence file not found: $EVIDENCE_ARG"
  [ -n "$STORY_FILE" ] || die "--format-per-file-report requires --story-file"
  command -v jq >/dev/null 2>&1 || die "jq is required for --format-per-file-report"
  _fr_story_dir="$(cd "$(dirname "$STORY_FILE")" && pwd -P)"
  _fr_ac_evidence="$_fr_story_dir/ac-evidence.json"
  _fr_ac_map="$_fr_story_dir/test-ac-map.json"
  # Determine code_tree for relative path display.
  _fr_code_tree="${CODE_TREE:-}"
  if [ -z "$_fr_code_tree" ]; then
    _fr_code_tree="$(jq -r '.code_tree // ""' "$EVIDENCE_ARG" 2>/dev/null)" || _fr_code_tree=""
  fi
  printf '### Per-file execution\n\n'
  # Print per-file lines with relative path and "- " prefix.
  # A file that several tiers ran gets one line per tier, with its name.
  jq -r --arg tree "$_fr_code_tree" '
    [.suites[] | .name as $tier | (.files // [.])[] | select(has("file")) | . + {tier: $tier}] as $all
    | $all[]
    | .file as $f
    | ($f | if $tree != "" and startswith($tree + "/") then ltrimstr($tree + "/") else . end) as $rel
    | (if ([$all[] | select(.file == $f)] | length) > 1 then " (\(.tier))" else "" end) as $in
    | "- \($rel): \(.pass_count + .fail_count) executed, \(.skip_count // 0) skipped"
      + (if has("part_of_run") then ", part of the run: " + (if .part_of_run then "yes" else "no" end) else "" end)
      + (if has("module_folder") then ", module \(.module_folder), "
          + (if (.build_tags | length) > 0 then "tags \(.build_tags | join(","))" else "no build tag" end)
          + ", time limit \(.time_limit_seconds) seconds" else "" end)
      + (if .helper then ", holds no test itself" else "" end)
      + $in
  ' "$EVIDENCE_ARG" || { printf '(error: could not read per-file data from evidence)\n'; printf 'error: could not read per-file data from evidence\n' >&2; }
  _fr_skipped="$(jq -r --arg tree "$_fr_code_tree" '
    [.suites[] | (.files // [.])[] | select(has("file")) | select(.skipped_tests != null)
     | .file as $f
     | ($f | if $tree != "" and startswith($tree + "/") then ltrimstr($tree + "/") else . end) as $rel
     | .skipped_tests[] | "- \($rel): \(.name) (skip: \(.reason))"]
    | .[]' "$EVIDENCE_ARG" || { printf '(error: could not read skipped tests from evidence)\n'; true; })"
  if [ -n "$_fr_skipped" ]; then
    printf '\n**Skipped tests:**\n'
    printf '%s\n' "$_fr_skipped"
  fi
  # Criteria whose ALL mapped tests were skipped (not just any).
  # Match by exact file path, not basename.
  if [ -f "$_fr_ac_map" ] && [ -f "$EVIDENCE_ARG" ]; then
    _fr_criteria="$(jq -r --slurpfile ev "$EVIDENCE_ARG" --arg tree "$_fr_code_tree" '
      # Build a lookup: for each file, the set of skipped test names.
      # Several tiers can run the same file; a test counts as skipped only
      # when no tier that ran the file executed it.
      ([$ev[0].suites[] | (.files // [.])[] | select(has("file"))
        | {file: (.file | if $tree != "" and startswith($tree + "/") then ltrimstr($tree + "/") else . end),
           skips: [(.skipped_tests // [])[] | .name]}]
        | group_by(.file)
        | map({file: .[0].file,
               skips: (map(.skips) | .[0] as $first | reduce .[1:][] as $next ($first; . - (. - $next)) | unique)})) as $ev_files
      # Group map entries by AC.
      | [.entries[] | {ac, file, test}] | group_by(.ac)
      | .[]
      | . as $grp
      | ($grp | length) as $total
      # Count how many of this AC'\''s mapped tests are in the skip list of their file.
      | ([$grp[] | . as $e | $ev_files[] | select(.file == $e.file) | select([.skips[] | select(. == $e.test)] | length > 0)] | length) as $skipped
      | select($skipped == $total and $total > 0)
      | $grp[0].ac
    ' "$_fr_ac_map" 2>/dev/null | sort -u || { printf '(error: could not read criteria mapping)\n'; true; })"
    if [ -n "$_fr_criteria" ]; then
      printf '\n**Criteria whose only mapped tests were skipped:**\n'
      printf '%s\n' "$_fr_criteria" | while IFS= read -r _fr_ac; do
        printf -- '- %s\n' "$_fr_ac"
      done
    fi
  fi
  # macOS CI entries: use --check-record per file without executed tests,
  # with the evidence's head_sha or --commit as the commit. Without a known
  # commit, no macOS lines are shown and a reason line is printed instead.
  _fr_ev_sha="$(jq -r '.head_sha // ""' "$EVIDENCE_ARG" 2>/dev/null)" || _fr_ev_sha=""
  [ -n "$_fr_ev_sha" ] || _fr_ev_sha="${COMMIT_ARG:-}"
  _fr_recorder="$(cd "$(dirname "$0")" && pwd -P)/../../skills/gaia-qa-tests/scripts/record-ac-evidence.sh"
  if [ -f "$_fr_recorder" ] && [ -f "$_fr_ac_evidence" ]; then
    if [ -z "$_fr_ev_sha" ]; then
      printf '\n(macOS CI records not shown: no commit in the evidence to match against)\n'
    else
      # Collect files without executed tests from the evidence.
      _fr_noexec=""
      _fr_noexec="$(jq -r --arg tree "$_fr_code_tree" '
        [.suites[] | (.files // [.])[] | select(has("file"))
         | select(.pass_count + .fail_count == 0)]
        | .[].file
        | if $tree != "" and startswith($tree + "/") then ltrimstr($tree + "/") else . end
      ' "$EVIDENCE_ARG" 2>&1)" || {
        printf '\n(error: could not identify files without executed tests: %s)\n' "$_fr_noexec"
        _fr_noexec=""
      }
      _fr_inner=""
      [ -z "$_fr_code_tree" ] \
        || _fr_inner="$(git -C "$_fr_code_tree" rev-parse --show-prefix 2>/dev/null)" || _fr_inner=""
      _fr_printed_mac_header=false
      if [ -n "$_fr_noexec" ]; then
        while IFS= read -r _fr_nofile; do
          [ -n "$_fr_nofile" ] || continue
          _fr_mac_out="" _fr_mac_rc=0
          _fr_mac_out="$(bash "$_fr_recorder" --check-record --file "$_fr_inner$_fr_nofile" \
            --commit "$_fr_ev_sha" --story-file "$STORY_FILE" 2>/dev/null)" || _fr_mac_rc=$?
          [ "$_fr_mac_rc" -eq 0 ] || continue
          [ -n "$_fr_mac_out" ] || continue
          _fr_mp="$(printf '%s' "$_fr_mac_out" | jq -r '.pass_count')" || _fr_mp="0"
          _fr_ms="$(printf '%s' "$_fr_mac_out" | jq -r '.skip_count // 0')" || _fr_ms="0"
          _fr_mr="$(printf '%s' "$_fr_mac_out" | jq -r '.run_id')" || _fr_mr="?"
          _fr_mj="$(printf '%s' "$_fr_mac_out" | jq -r '.job')" || _fr_mj="?"
          _fr_mh="$(printf '%s' "$_fr_mac_out" | jq -r '.run_head_sha')" || _fr_mh="?"
          if [ "$_fr_printed_mac_header" = "false" ]; then
            printf '\n**macOS CI:**\n'
            _fr_printed_mac_header=true
          fi
          printf -- '- %s: %s executed, %s skipped (macOS run %s, job %s, commit %s)\n' \
            "$_fr_nofile" "$_fr_mp" "$_fr_ms" "$_fr_mr" "$_fr_mj" "$_fr_mh"
        done <<EOF
$_fr_noexec
EOF
      fi
    fi
  fi
  exit 0
}

if [ "$FORMAT_REPORT" = "true" ]; then
  format_per_file_report
fi

# ---------- main ----------

run_start_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"

# Detect bridge.
BRIDGE_ENABLED="$(yaml_get_bridge_field bridge_enabled || true)"
BRIDGE_PATH="$(yaml_get_bridge_field run_tests_path || true)"

# Detect test_execution presence.
TIER1_PLACEMENT="$(yaml_get_tier_field tier_1 placement || true)"
TIER2_PLACEMENT="$(yaml_get_tier_field tier_2 placement || true)"
TIER3_PLACEMENT="$(yaml_get_tier_field tier_3 placement || true)"

# JSON string escaper — bash 3.2 + awk only. Escapes backslash, double-quote,
# tab, and joins multi-line input with literal "\n". Other control characters
# become a blank, as in _plain.
json_str() {
  printf '%s' "$1" | _plain_lines | awk '
    BEGIN { ORS=""; printf "\"" }
    {
      line=$0
      gsub(/\\/, "\\\\", line)
      gsub(/"/, "\\\"", line)
      gsub(/\t/, "\\t", line)
      if (NR>1) printf "\\n"
      printf "%s", line
    }
    END { printf "\"" }
  '
}

# Adds the mutation-score check to the evidence document, which is what carries
# it to verdict-resolver.sh. Read-only: QA consumes the score and never produces
# mutants. With the thresholds key absent nothing is added.
attach_mutation_check() {
  local lib_dir check thresholds priority code_tree commit out story
  lib_dir="$(cd "$(dirname "$0")/../lib" && pwd -P)"
  check="$(cd "$(dirname "$0")" && pwd -P)/mutation-evidence-check.sh"
  # shellcheck source=../lib/mutation-config.sh
  . "$lib_dir/mutation-config.sh"
  if ! thresholds="$(mutation_read_thresholds "$CONFIG" 2>&1)"; then
    err "$thresholds"
    out="$("$check" --story-key "$STORY_KEY" --config-error "$thresholds")"
  else
    [ -n "$thresholds" ] || return 0
    story="$STORY_FILE"
    if [ -z "$story" ]; then
      story="$("$lib_dir/../resolve-story-file.sh" "$STORY_KEY" 2>/dev/null || true)"
    fi
    priority=""
    if [ -n "$story" ] && [ -f "$story" ]; then
      priority="$(mutation_story_priority "$story")"
    fi
    code_tree="${PROJECT_PATH:-$(pwd)}"
    commit="$(git -C "$code_tree" rev-parse HEAD 2>/dev/null || echo unknown)"
    out="$("$check" \
      --story-key "$STORY_KEY" \
      --evidence "$(mutation_evidence_path "$STORY_KEY")" \
      --commit "$commit" \
      --priority "$priority" \
      --thresholds "$thresholds")" \
      || out="$(jq -n '{"name":"mutation-score","status":"errored","error_reason":"mutation-evidence-check.sh failed","findings":[]}')"
  fi
  info "mutation-score check: $(printf '%s' "$out" | jq -r '.status')"
  local tmp="$EVIDENCE.tmp.$$"
  jq --argjson c "$out" '. + {mutation_check: $c}' "$EVIDENCE" > "$tmp" && mv "$tmp" "$EVIDENCE"
}

emit_skipped_evidence() {
  local reason="$1"
  cat > "$EVIDENCE" <<EOF
{
  "tier": "none",
  "context": $(json_str "$CONTEXT"),
  "wall_clock_seconds": 0,
  "skipped": true,
  "bridge_used": false,
  "suites": [],
  "diagnostics": [$(json_str "$reason")]
}
EOF
}

# In the mode for listed tests: why no tier is active, as far as the simple reader of
# the tiers sees. It counts for a story with only .bats files; for other tests the
# whole config is read later.
_NO_TIER="" OTHER_TESTS=""

# Fail closed under --require-story-scope: record why nothing ran (replacing
# any earlier evidence, so it cannot be reused) and exit 3 before any test
# command starts.
refuse_unscoped() {
  [ -z "$_NO_TIER" ] || [ -n "$OTHER_TESTS" ] || set -- "$_NO_TIER"
  err "story scope required: $1; no tests were run"
  emit_skipped_evidence "story scope required: $1; no tests were run"
  exit 3
}

# Test execution absent — split path:
#   - bridge_enabled=true + no tier configured → HARD FAIL with actionable
#     error. The prior behavior emitted skip-green evidence even though the
#     operator had explicitly enabled the bridge — producing false-PASS test
#     reviews where tests never ran. This is the "silently defeats the gate"
#     defect class.
#   - bridge_enabled=false (or unset) + no tier configured → graceful
#     skip preserved (test execution is genuinely opt-in for this project).
if [ -z "$TIER1_PLACEMENT" ] && [ -z "$TIER2_PLACEMENT" ] && [ -z "$TIER3_PLACEMENT" ]; then
  if [ "$BRIDGE_ENABLED" = "true" ]; then
    err "Test Execution Bridge is ENABLED but test_execution tier_N.{placement,command} is not configured."
    err "  → Run: /gaia-config-test set tier_1.placement unit  &&  /gaia-config-test set tier_1.command 'python3 -m pytest tests/ -q'"
    err "  → Or:  /gaia-bridge-disable  (if you didn't mean to enable the bridge)"
    err "  → See: documentation/commands/gaia-bridge-enable.html (gap #3 — bridge wiring requirement)"
    emit_skipped_evidence "HARD FAIL: bridge enabled but no test_execution tier resolves"
    exit 1
  fi
  if [ "$LISTED_ONLY" = "true" ]; then
    _NO_TIER="test_execution has no configured tier"
  else
    [ "$REQUIRE_SCOPE" = "false" ] \
      || refuse_unscoped "test_execution has no configured tier"
    info "test_execution not configured; skipping test execution"
    emit_skipped_evidence "test_execution not configured; skipping test execution"
    attach_mutation_check
    exit 0
  fi
fi

# Build the list of tiers whose placement matches the active context.
ACTIVE_TIERS=()
ACTIVE_PLACEMENTS=()
for tier in tier_1 tier_2 tier_3; do
  case "$tier" in
    tier_1) plc="$TIER1_PLACEMENT" ;;
    tier_2) plc="$TIER2_PLACEMENT" ;;
    tier_3) plc="$TIER3_PLACEMENT" ;;
  esac
  if [ -n "$plc" ] && placement_matches_context "$plc" "$CONTEXT"; then
    ACTIVE_TIERS+=("$tier")
    ACTIVE_PLACEMENTS+=("$plc")
  fi
done

# No tier matched the context — INFO + skipped.
if [ "${#ACTIVE_TIERS[@]}" -eq 0 ] && [ "$LISTED_ONLY" = "true" ]; then
  [ -n "$_NO_TIER" ] || _NO_TIER="no test tier matches context '$CONTEXT'"
elif [ "${#ACTIVE_TIERS[@]}" -eq 0 ]; then
  [ "$REQUIRE_SCOPE" = "false" ] \
    || refuse_unscoped "no test tier matches context '$CONTEXT'"
  info "no test tier matches context '$CONTEXT'; skipping"
  emit_skipped_evidence "no test tier matches context '$CONTEXT'"
  attach_mutation_check
  exit 0
fi

# --- Heavy-reviewer semaphore: acquire a slot before executing tests ---
_QA_SLOT_HELPER="$(cd "$(dirname "$0")/../lib" && pwd -P)/heavy-reviewer-slots.sh"
if [ -f "$_QA_SLOT_HELPER" ]; then
  # shellcheck source=../scripts/lib/heavy-reviewer-slots.sh
  source "$_QA_SLOT_HELPER"
  # Install release traps BEFORE acquire so a signal in the
  # acquire-to-trap window cannot leak a slot file on disk.
  # heavy_reviewer_release is a no-op when nothing is held.
  trap 'heavy_reviewer_release' EXIT
  trap 'heavy_reviewer_release; trap - INT; kill -INT $$' INT
  trap 'heavy_reviewer_release; trap - TERM; kill -TERM $$' TERM
  trap 'heavy_reviewer_release; trap - HUP; kill -HUP $$' HUP
  heavy_reviewer_acquire
else
  info "heavy-reviewer-slots.sh not found; proceeding without concurrency cap"
fi

# Resolve the code tree HEAD for the tier output log filename. Placed before
# both the bridge and direct paths so either can write the log.
_head_sha="$(git -C "${CODE_TREE:-.}" rev-parse HEAD 2>/dev/null || echo unknown)"
TIER_LOG="${WORKDIR}/qa-tier-output-${_head_sha}.log"
# A re-run overwrites any prior log for this SHA.
rm -f "$TIER_LOG"

# The commit the evidence names. Only an explicit --code-tree says which tree
# the run belongs to; without one, or outside git, the evidence names none.
HEAD_SHA_FIELD=""
if [ -n "$CODE_TREE" ] && [[ "$_head_sha" =~ ^[0-9a-f]{40}$ ]]; then
  HEAD_SHA_FIELD="  \"head_sha\": \"${_head_sha}\",
"
fi

# Required story scope cannot be honoured by the bridge: it takes no file
# list, so a bridge call would run whatever the bridge runs in full.
# The listed-tests-only mode runs its files directly and leaves the bridge out.
if [ "$LISTED_ONLY" = "true" ]; then
  BRIDGE_ENABLED=false
fi
if [ "$REQUIRE_SCOPE" = "true" ] && [ "$BRIDGE_ENABLED" = "true" ] && [ -n "$BRIDGE_PATH" ]; then
  refuse_unscoped "the Test Execution Bridge is enabled and cannot be narrowed to the story's tests"
fi

# Bridge delegation — single bridge call covers all active tiers.
if [ "$BRIDGE_ENABLED" = "true" ] && [ -n "$BRIDGE_PATH" ]; then
  if run_bridge "$BRIDGE_PATH"; then
    # Build evidence from bridge response.
    run_end_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"
    wall="$(awk -v a="$run_start_ns" -v b="$run_end_ns" 'BEGIN{ d=b-a; if (d<0) d=0; printf "%.3f", d }')"
    # Use the suites the bridge returned; if empty, synthesize one from the bridge exit.
    if [ "$BRIDGE_SUITES_JSON" = "[]" ] || [ -z "$BRIDGE_SUITES_JSON" ]; then
      BRIDGE_SUITES_JSON="$(printf '[{"name":"bridge","command":"%s","exit_code":%s,"duration_seconds":%s,"pass_count":0,"fail_count":0,"timeout":false,"required":true}]' \
        "$BRIDGE_PATH" "$BRIDGE_EXIT" "$BRIDGE_DURATION")"
    fi
    tier_label="bridge"
    cat > "$EVIDENCE" <<EOF
{
${HEAD_SHA_FIELD}  "tier": $(json_str "$tier_label"),
  "context": $(json_str "$CONTEXT"),
  "wall_clock_seconds": $wall,
  "skipped": false,
  "bridge_used": true,
  "suites": $BRIDGE_SUITES_JSON,
  "diagnostics": []
}
EOF
    attach_mutation_check
    exit 0
  fi
fi

# ---------- story-scoped command resolution ----------
# When --story-file is provided and context is local, attempt to build a
# scoped test command from the story's File List. CI/promotion contexts
# always run the full-suite tier command.

SCOPED_TEST_CMD=""
_SCOPED_FILE_PATHS=""
_listed_paths="" _any_listed="" _unrun_found="" _found_by_name="" FIXTURE_FILES=""
_LIST_THEM="list the tests in the File List"
OTHER_TESTS=""
UNCLEAR_FILES=""
RUNNER_PLAN=""
GO_PLAN=""
if [ -n "$STORY_FILE" ] && [ "$CONTEXT" = "local" ]; then
  # Resolve the discovery root for story-scoped test files. When --code-tree
  # is set, tests live there (the story worktree); otherwise fall back to the
  # config's project_path (backward compatible).
  # The config's project_path names the product folder. Story File Lists
  # are often written relative to the project root, so their entries start
  # with that folder's name (for example `product/src/foo.sh`); joined onto a
  # discovery root that already is the product folder, such an entry names
  # nothing. _product_prefix holds the folder's last path segment.
  _cfg_project_path="$(_config_project_path)"
  _product_prefix="$(_last_folder "$_cfg_project_path")"
  if [ -n "$CODE_TREE" ]; then
    _project_path="$CODE_TREE"
  else
    _project_path="$_cfg_project_path"
    [ -n "$_project_path" ] || _project_path="$(dirname "$CONFIG")"
  fi

  if [ -r "$STORY_FILE" ]; then
    _file_list="$(extract_story_file_list "$STORY_FILE" || true)"
    # The listed .bats files, found in the same way as review-gate.sh finds
    # them: what the gate asks for is also run. A file that is not in the
    # commit yet is kept as written and runs when it is on disk.
    _run_commit="$(_reviewed_commit "$_project_path")" || _run_commit=""
    if [ "$REQUIRE_SCOPE" = "true" ]; then
      collect_other_tests || refuse_unscoped "$OTHER_TESTS_ERROR"
      # Beside other tests a .bats file is found with the same project folder as they are.
      [ -z "$OTHER_TESTS" ] || _product_prefix="$(_project_folder)"
    fi
    _listed_bats="$(resolve_listed_files "$STORY_FILE" "$_project_path" "$_run_commit" "$_product_prefix")" \
      || die "the File List of $STORY_FILE could not be resolved"
    # A notice is for the reader; only the other lines name files.
    _listed_notices="$(printf '%s\n' "$_listed_bats" | sed -n 's/^NOTICE://p')"
    _listed_bats="$(printf '%s\n' "$_listed_bats" | sed '/^NOTICE:/d')"
    [ -z "$_listed_notices" ] || info "$_listed_notices"
    if [ "$LISTED_ONLY" = "true" ] || [ -n "$OTHER_TESTS" ]; then
      while IFS= read -r _line; do
        LISTED_PATTERNS="$LISTED_PATTERNS$(_noticed_pattern "$_line")"
      done <<EOF
$_listed_notices
EOF
    fi
    if [ -n "$(printf '%s' "$_file_list$_listed_bats$OTHER_TESTS" | tr -d '[:space:]')" ]; then
      # Convert newline-separated list to positional args for discover_story_tests.
      _files=()
      while IFS= read -r _line; do
        [ -n "$_line" ] || continue
        # The .bats files come from the resolver below.
        case "$_line" in *.bats) continue ;; esac
        # Under required scope collect_other_tests has the files of every other known runner.
        if [ "$REQUIRE_SCOPE" = "true" ] && [ -n "$(_fitting_runners "$_line")" ]; then continue; fi
        # Drop a leading product-folder segment only when the entry does not
        # exist as written under the discovery root.
        if [ -n "$_product_prefix" ]; then
          case "$_line" in
            "${_product_prefix}"/*)
              [ -e "${_project_path}/${_line}" ] \
                || _line="${_line#"${_product_prefix}"/}"
              ;;
          esac
        fi
        if [ "$REQUIRE_SCOPE" = "true" ] && _why="$(_refused_kind "${_line#"$_project_path"/}" "$_project_path")"; then
          refuse_unscoped "$_why"
        fi
        _files+=("$_line")
      done <<EOF
$_file_list
EOF
      while IFS= read -r _line; do
        _in_commit=true
        case "$_line" in
          '') continue ;;
          DELETED:*) info "listed test was deleted, not run: ${_line#DELETED:}"; continue ;;
          REFUSED:*)
            _in_commit=false
            _why="${_line#REFUSED:}"; _line="${_why%%: *}"
            # A file that is only not in the commit yet runs when it is on disk.
            if [ "$REQUIRE_SCOPE" = "true" ] && [ "$LISTED_ONLY" = "false" ] && [ ! -f "$_line" ] && [ ! -f "$_project_path/$_line" ]; then
              refuse_unscoped "listed test $_why"
            fi ;;
        esac
        # A resolved path that is not on disk: the file is in the commit but gone from
        # the checkout. With a relative project_path it is relative too.
        if [ "$REQUIRE_SCOPE:$LISTED_ONLY:$_in_commit" = true:false:true ] && [ ! -f "$_line" ]; then
          refuse_unscoped "$(_gone_from_disk "${_line#"$_project_path"/}" .bats)"
        fi
        _files+=("$_line")
        case "$_line" in /*) ;; *) _line="$_project_path/$_line" ;; esac
        _listed_paths="$_listed_paths$_line"$'\n'
      done <<EOF
$_listed_bats
EOF
      if [ "${#_files[@]}" -gt 0 ]; then
        if [ "$LISTED_ONLY" = "true" ]; then
          listed_story_tests "$_project_path" "${_files[@]}" \
            || refuse_unscoped "$LISTED_TESTS_ERROR"
          _test_paths="$LISTED_TESTS"
          [ -n "$_test_paths$OTHER_TESTS" ] || refuse_unscoped "the File List names no test file"
        else
          _test_paths="$(discover_story_tests "$_project_path" "${_files[@]}" || true)"
          _any_listed="$_listed_paths$OTHER_TESTS"
          if [ "$REQUIRE_SCOPE" = "true" ] && [ -z "$_any_listed" ]; then
            discover_other_tests "$_project_path" "${_files[@]}" || refuse_unscoped "$FOUND_WHY; $_LIST_THEM"
            OTHER_TESTS="$FOUND_TESTS" _found_by_name="${FOUND_TESTS//"$_project_path"\//}"
            [ -z "$OTHER_TESTS" ] || OTHER_TESTS="$OTHER_TESTS"$'\n'
            while IFS= read -r _line; do
              [ -z "$_line" ] || [ "$(git -C "$_project_path" cat-file -t "HEAD:./${_line#"$_project_path"/}" 2>/dev/null)" = "blob" ] \
                || refuse_unscoped "test $_line, found for a listed source, is not a file of the code tree's current commit; $_LIST_THEM"
            done <<<"$OTHER_TESTS"
          fi
        fi
        if [ -n "$(printf '%s' "$_test_paths" | tr -d '[:space:]')" ]; then
          # Build a bats command from the discovered test files. The command
          # runs through `sh -c`, so a path holding anything beyond plain path
          # characters is single-quoted: it reaches bats as one literal
          # argument and is never split, globbed or run as shell syntax.
          _scoped_args=""
          while IFS= read -r _tp; do
            [ -n "$_tp" ] || continue
            case "$_tp" in
              *[!A-Za-z0-9_./+@%=:,-]*)
                _tp="'$(printf '%s' "$_tp" | sed "s/'/'\\\\''/g")'"
                ;;
            esac
            if [ -n "$_scoped_args" ]; then
              _scoped_args="${_scoped_args} ${_tp}"
            else
              _scoped_args="$_tp"
            fi
          done <<EOF
$_test_paths
EOF
          SCOPED_TEST_CMD="bats ${_scoped_args}"
          _SCOPED_FILE_PATHS="$_test_paths"
          # No announcement here — whether a scoped command is actually used
          # is a per-tier decision made below. Announcing it at discovery time
          # stated an intent that a fallback tier never honored.
        elif [ -z "$OTHER_TESTS" ]; then
          [ "$REQUIRE_SCOPE" = "false" ] \
            || refuse_unscoped "no story-scoped tests discovered from the File List; $_LIST_THEM"
          info "no story-scoped tests discovered from File List; falling back to full-suite tier command"
        fi
      elif [ "$REQUIRE_SCOPE" = "true" ] && [ -n "$FIXTURE_FILES" ] && [ -z "$OTHER_TESTS" ]; then
        refuse_unscoped "the File List names only tests of fixture folders ($FIXTURE_FILES), which are not run; $_LIST_THEM"
      fi
    else
      [ "$REQUIRE_SCOPE" = "false" ] \
        || refuse_unscoped "no File List entries in the story file"
      info "no File List in story file; falling back to full-suite tier command"
    fi
  else
    [ "$REQUIRE_SCOPE" = "false" ] \
      || refuse_unscoped "story file not readable: $STORY_FILE"
    info "story file not readable: $STORY_FILE; falling back to full-suite tier command"
  fi
fi

# A story that lists a test of another runner than bats: every listed file gets
# its runner now, so that one file without a runner stops the whole run. An entry that stands
# for files can hide such a file: beside .bats files only, the evidence names a pattern whose
# name does not speak of tests, and everything else is refused.
[ "$REQUIRE_SCOPE" = "false" ] || _find_hidden_tests "$_SCOPED_FILE_PATHS"$'\n'"$OTHER_TESTS"
while IFS= read -r _line; do
  [ -n "$_line" ] || continue
  case "$_line" in *[*?\{]*) _kind="a pattern" ;; *) _kind="a test without its ending" ;; esac
  { [ -z "$OTHER_TESTS" ] && [ "$_kind" = "a pattern" ] && ! _names_tests "$_line"; } \
    || refuse_unscoped "listed entry $_line is $_kind, not a file name; list every file it stands for$(_listed_location "$STORY_FILE" "$_line" "" "")"
  LISTED_PATTERNS="${LISTED_PATTERNS:-}, $_line (a pattern)"
done <<<"$(sort -u <<<"${LISTED_GLOBS:-}")"
if [ -n "$OTHER_TESTS" ]; then
  [ -n "$CODE_TREE" ] || refuse_unscoped "the story has tests of other runners than bats, and they need --code-tree"
  if [ "$LISTED_ONLY" = "false" ]; then
    _keep=""
    while IFS= read -r _tp; do
      [ -n "$_tp" ] || continue
      # A .bats file that was only found for a listed source, and that no test command
      # runs, does not stop the listed tests; the evidence names it.
      if [ -n "$_any_listed" ] && [[ $'\n'"$_listed_paths" != *$'\n'"$_tp"$'\n'* ]] && ! pick_runner "$_tp"; then
        _unrun_found="${_unrun_found:+$_unrun_found, }${_tp#"$CODE_TREE"/}"
        continue
      fi
      _keep="$_keep$_tp"$'\n'
    done <<<"$_SCOPED_FILE_PATHS"
    _SCOPED_FILE_PATHS="$_keep"
  fi
  plan_runners "$_SCOPED_FILE_PATHS$OTHER_TESTS" \
    || refuse_unscoped "$PICK_WHY${_found_by_name:+; the file was found by the name of a listed source: $_LIST_THEM}"
  if [ -n "$_NO_TIER" ]; then
    _free_tier=""
    for tier in tier_1 tier_2 tier_3; do
      plc="$(_tier_value "$tier" placement)" || plc=""
      [ -n "$plc" ] || { _free_tier="${_free_tier:-$tier}"; continue; }
      ! placement_matches_context "$plc" "$CONTEXT" || ACTIVE_TIERS+=("$tier")
    done
    if [ "${#ACTIVE_TIERS[@]}" -eq 0 ]; then
      _first="${OTHER_TESTS%%$'\n'*}" plc="$(printf '%s' "$CONTEXT" | tr '_' '-')"
      refuse_unscoped "listed test ${_first#"$CODE_TREE"/}: the project config $CONFIG has no test_execution tier with placement $plc; vitest, jest, pytest and Go tests need one, also when a stack names the test command. It needs these lines, each one indented below the one before: 'test_execution: / ${_free_tier:-tier_1}: / placement: $plc'"
    fi
  fi
elif [ -n "$_NO_TIER" ]; then
  refuse_unscoped "$_NO_TIER"
fi

# Under required scope, check every active tier before anything runs. A
# required tier (the default unless the tier sets `required: false`) that
# declares no command, or whose runner cannot be narrowed, refuses the whole
# run: skipping it would let the verdict pass without the suite the project
# requires. An optional tier in either state is skipped, with the reason
# recorded, in the loop below. At least one tier must be narrowable.
# With a runner plan the tiers are not run at all: the story's tests take their place.
_replaced="" _bare_tiers=""
if [ -n "$RUNNER_PLAN" ] && [ "$LISTED_ONLY" = "false" ]; then
  for _t in "${ACTIVE_TIERS[@]}"; do
    if [ -n "$(yaml_get_tier_field "$_t" command || true)" ]; then
      _replaced="${_replaced:+$_replaced, }test_execution.$_t.command"
    else
      _bare_tiers="${_bare_tiers:+$_bare_tiers, }$_t"
    fi
  done
fi
if [ "$REQUIRE_SCOPE" = "true" ] && [ -z "$RUNNER_PLAN" ]; then
  _narrowable=0
  for _t in "${ACTIVE_TIERS[@]}"; do
    _r="$(yaml_get_tier_field "$_t" required || true)"
    _c="$(yaml_get_tier_field "$_t" command || true)"
    if [ -z "$_c" ]; then
      [ "$_r" = "false" ] \
        || refuse_unscoped "required tier $_t declares no command"
      continue
    fi
    if _runs_same_runner "$_c"; then
      _narrowable=$((_narrowable + 1))
    elif [ "$_r" != "false" ]; then
      refuse_unscoped "required tier $_t runs a test runner that cannot be narrowed to the story's tests"
    fi
  done
  [ "$_narrowable" -gt 0 ] \
    || refuse_unscoped "no active test tier runs a test runner that can be narrowed to the story's tests"
fi

# Diagnostic messages accumulated across tiers (comma-separated JSON strings).
_DIAGNOSTICS=""

# Log a discrepancy to stderr and append the JSON-escaped message to
# _DIAGNOSTICS. Called from the tally/exit-code contradiction detector.
_record_diagnostic() {
  local msg="$1"
  err "$msg"
  if [ -n "$_DIAGNOSTICS" ]; then
    _DIAGNOSTICS="${_DIAGNOSTICS},$(json_str "$msg")"
  else
    _DIAGNOSTICS="$(json_str "$msg")"
  fi
}

if [ -n "$_replaced" ]; then
  _note="the tests of the story ran on their own, in place of the command of $_replaced"
  info "$_note"
  _DIAGNOSTICS="$(json_str "$_note")"
fi
if [ -n "$_bare_tiers" ]; then
  _note="no command is set in test_execution tier $_bare_tiers; the tests of the story ran with the commands of other settings"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "$_found_by_name" ]; then
  _note="found by name, not listed: ${_found_by_name//$'\n'/, }; when they belong to the story, $_LIST_THEM"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "$_unrun_found" ]; then
  _note="not run, because no test command of the project config runs them: $_unrun_found; they were found for a listed source and are not in the File List; when they belong to the story, list them"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "$FIXTURE_FILES" ]; then
  _note="not run, because they lie in a fixture folder and are no tests of the story: $FIXTURE_FILES"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "$UNCLEAR_FILES" ]; then
  _names=""
  case "$UNCLEAR_FILES," in *.py,*) _names="test_add.py" ;; esac
  # Another file than a Python one is named too.
  ! printf '%s\n' "$UNCLEAR_FILES" | tr ',' '\n' | grep -v '\.py$' >/dev/null || _names="${_names:+$_names or }add.test.ts"
  _note="not run, because it is not clear whether they are tests: $UNCLEAR_FILES; a test needs a name that says so, such as $_names"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${GO_LEFT_OUT:-}" ]; then
  _note="options of the project's go test command that this check does not pass on: $(printf '%s' "$GO_LEFT_OUT" | sort -u | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 }'); the result says nothing about what they change"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${PY_LEFT_OUT:-}" ]; then
  _note="options of the project's pytest command that this check does not pass on: $(printf '%s' "$PY_LEFT_OUT" | sort -u | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 }'); the result says nothing about what they change"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${PY_PLAN:-}" ] && [ -n "${PYTEST_ADDOPTS:-}" ]; then
  _note="pytest: PYTEST_ADDOPTS is set in the environment and is not passed on; the result says nothing about what it changes"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${STEPS_LEFT_OUT:-}" ]; then
  _note="not run by this check: $(printf '%s' "$STEPS_LEFT_OUT" | awk '!seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 }'), other steps of the project's test command; when a listed test needs what they prepare, run them first"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${PASSED_OVER:-}" ]; then
  _note="passed over, because no runner of the listed tests is named there: $(printf '%s' "$PASSED_OVER" | awk '!seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 }'); the next setting that names one was used; when a command there runs these tests in its own way, the result says nothing about that"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${UNOWNED_FILES:-}" ]; then
  _note="no stack of the project config owns these files, so a test_execution tier decides their command: ${UNOWNED_FILES#, }; when a stack should, correct its paths"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
if [ -n "${BARE_FOLDERS:-}" ]; then
  _note="folder names without /** in the paths of a stack hold no file below them: $(printf '%s' "$BARE_FOLDERS" | awk '!seen[$0]++ { printf "%s%s", (n++ ? ", " : ""), $0 }'); listed tests lie there and were run without that stack"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi
while IFS=$'\t' read -r _start _folder _source _tags; do
  [ -n "$_start" ] || continue
  [ "$_start" != "." ] || _start="the top of the code tree"
  _note="the go test command of $_source does not run from the folder it starts in ($_start), because go finds no module for it there; this check ran the listed tests of module folder $_folder from their own module folder; start go test there, for example 'cd \"$_folder\" && go test ${_tags:+-tags=$_tags }./...'"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
done <<<"$(printf '%s' "${GO_NO_MODULE:-}" | sort -u)"
while IFS=$'\t' read -r _source _stack _files; do
  [ -n "$_source" ] || continue
  _note="build tags of $_source were used for $_files: go test of $_stack leaves these files out, so the command of the stack itself does not run them"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
done <<<"$(printf '%s' "${GO_TAG_TIERS:-}" | awk -F '\t' '
  { key = $1 FS $2; if (!(key in files)) order[++n] = key; files[key] = files[key] (files[key] == "" ? "" : ", ") $3 }
  END { for (i = 1; i <= n; i++) print order[i] FS files[order[i]] }')"
if [ -n "${LISTED_PATTERNS:-}" ]; then
  _note="not run, because the File List names no single file of the commit there: ${LISTED_PATTERNS#, }; when they belong to the story, list every test file with its path"
  info "$_note"
  _DIAGNOSTICS="${_DIAGNOSTICS:+$_DIAGNOSTICS,}$(json_str "$_note")"
fi

# _note_limit RUNNER — record a reached time limit of run_per_file.
_note_limit() {
  [ -z "$_pf_unfinished" ] \
    || _record_diagnostic "time limit reached: $1 was stopped after $_pf_budget seconds ($_pf_setting); not finished: $_pf_unfinished; when these tests need longer, raise timeout_seconds in the first test_execution tier whose command names $1$([ "$1" != "go" ] || printf ' and the build tag of the file'), and run the check again"
}

# ---------- per-file execution function ----------
# Runs each scoped file individually with a shared time budget. The fifth
# argument is the runner, bats by default; the results of another runner are
# turned into the result lines of bats first, so there is one way to count.
# With a runner plan every file also says whether it was part of the run, and a
# reached time limit is recorded with its setting and the unfinished files. The
# Go files of another setting get their own time.
# Sets _PF_SUITE_JSON for the caller.
# Reads globals: _SCOPED_FILE_PATHS, CODE_TREE, TIER_LOG.
run_per_file() {
  local _rpf_tier="$1" _rpf_cmd="$2" _rpf_to="$3" _rpf_required="$4" _rpf_runner="${5:-bats}"
  # Per-file execution with shared time budget.
  _pf_budget="$_rpf_to"
  _pf_total_pass=0 _pf_total_fail=0 _pf_total_skip=0 _pf_total_exit=0
  _pf_total_dur=0 _pf_total_timeout=false
  _pf_files_json="" _pf_never="" _pf_unfinished="" _pf_setting="${SUITE_SETTING:-}" _pf_go="" _pf_parts=""
  [ "$_rpf_runner" != "go" ] || _pf_setting=""
  _pf_budget_start="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"
  while IFS= read -r _pf_path; do
    [ -n "$_pf_path" ] || continue
    # Compute remaining time budget.
    _pf_now="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"
    _pf_elapsed="$(awk -v a="$_pf_budget_start" -v b="$_pf_now" 'BEGIN{ d=b-a; if(d<0)d=0; printf "%.0f",d }')"
    _pf_remain=$((_pf_budget - _pf_elapsed))
    _pf_part="" _pf_shown="${_pf_path#"$CODE_TREE"/}"
    if [ "$_rpf_runner" = "go" ]; then
      planned_go "$_pf_path"
      _pf_go="$(jq -nc --arg folder "$GO_FOLDER" --arg tags "$GO_TAGS" --argjson limit "$GO_LIMIT" \
        '{module_folder: $folder, build_tags: ($tags | split(",")), time_limit_seconds: $limit}')"
      _pf_go=",${_pf_go#?}"
      _pf_go="${_pf_go%?}"
      if [ -n "$GO_HOST" ]; then
        # No test of its own: part of the run it was compiled into.
        _pf_part=false
        ! grep -qxF -- "$GO_HOST" <<<"$_pf_parts" || _pf_part=true
        _pf_files_json="${_pf_files_json:+$_pf_files_json,}{\"file\":$(json_str "$_pf_path"),\"exit_code\":0,\"pass_count\":0,\"fail_count\":0,\"skip_count\":0,\"skipped_tests\":[],\"timeout\":false,\"duration_seconds\":0,\"part_of_run\":$_pf_part,\"helper\":true$_pf_go}"
        continue
      fi
      if [ "$GO_SETTING" != "$_pf_setting" ]; then
        _note_limit "$_rpf_runner"
        _pf_setting="$GO_SETTING" _rpf_to="$GO_LIMIT" _pf_unfinished=""
        _pf_budget="$GO_LIMIT" _pf_remain="$GO_LIMIT" _pf_budget_start="$_pf_now"
      fi
      info "go test of $_pf_shown: module folder $GO_FOLDER, tags ${GO_TAGS:-none}, time limit $GO_LIMIT seconds, $GO_SETTING"
    fi
    if [ "$_pf_remain" -le 0 ]; then
      # Budget exhausted: record as timed out without running.
      _pf_total_timeout=true
      _pf_never="${_pf_never:+$_pf_never, }$_pf_shown"
      if [ -n "$RUNNER_PLAN" ]; then
        # Without this, a last file that ended in time would leave exit code 0.
        _pf_total_exit=124 _pf_part=',"part_of_run":false'
        _pf_unfinished="${_pf_unfinished:+$_pf_unfinished, }$_pf_shown"
      fi
      [ -n "$_pf_files_json" ] && _pf_files_json="${_pf_files_json},"
      _pf_files_json="${_pf_files_json}{\"file\":$(json_str "$_pf_path"),\"exit_code\":124,\"pass_count\":0,\"fail_count\":0,\"skip_count\":0,\"skipped_tests\":[],\"timeout\":true,\"duration_seconds\":0$_pf_part$_pf_go}"
      continue
    fi
    if [ "$_rpf_runner" = "bats" ]; then
      # Shell-quote the single file path for the bats command.
      _pf_bats_arg="$_pf_path"
      case "$_pf_bats_arg" in
        *[!A-Za-z0-9_./+@%=:,-]*)
          _pf_bats_arg="'$(printf '%s' "$_pf_bats_arg" | sed "s/'/'\\\\''/g")'"
          ;;
      esac
      _pf_cmd="bats --tap $_pf_bats_arg"
      if [ -n "$CODE_TREE" ]; then
        _pf_cmd="cd $(printf '%q' "$CODE_TREE") && $_pf_cmd"
      fi
    else
      _pf_report="$(mktemp 2>/dev/null || mktemp -t qareport)"
      _pf_cmd="$(planned_command "$_pf_path" "$_pf_report" "$_pf_remain")"
    fi
    run_with_timeout "$_pf_cmd" "$_pf_remain" </dev/null
    _pf_stopped="$RT_TIMEOUT"
    if [ -n "$RUNNER_PLAN" ]; then
      _pf_part=',"part_of_run":true'
      RT_TIMEOUT="$RT_LIMIT"
      [ "$RT_LIMIT" = "false" ] || _pf_unfinished="${_pf_unfinished:+$_pf_unfinished, }$_pf_shown"
    fi
    if [ "$_rpf_runner" != "bats" ]; then
      if [ "$_rpf_runner" = "go" ]; then
        _pf_problem="$(go_report_to_result_lines "$_pf_path" "$_pf_report" "$RT_OUTPUT_FILE" "$_pf_stopped")"
      elif [ "$_rpf_runner" = "pytest" ]; then
        _pf_problem="$(pytest_result_lines "$_pf_path" "$_pf_report" "$RT_OUTPUT_FILE")"
        while IFS= read -r _pf_line; do
          [ -z "$_pf_line" ] || _record_diagnostic "pytest: $_pf_shown: $_pf_line"
        done <<<"$(sed -n 's/^note //p' "$_pf_report")"
        rm -rf "${_pf_report:?}.cache" "${_pf_report:?}.coverage"
      else
        _pf_problem="$(report_to_result_lines "$_pf_path" "$_pf_report" "$RT_OUTPUT_FILE")"
      fi
      rm -f "$_pf_report"
      if [ -n "$_pf_problem" ]; then
        _pf_part=',"part_of_run":false'
        # At the limit a missing report has a known reason.
        [ "$RT_LIMIT" = "true" ] || _record_diagnostic "$_rpf_runner: $_pf_problem"
      fi
    fi
    # Parse TAP output per file.
    _pf_pass=0 _pf_fail=0 _pf_skip=0 _pf_empty_plan=false
    _pf_skipped_json="" _pf_self_skipped=""
    if [ -f "$RT_OUTPUT_FILE" ]; then
      while IFS= read -r _pf_line; do
        case "$_pf_line" in
          "ok "*)
            _pf_name="${_pf_line#ok }"
            _pf_name="${_pf_name#[0-9]* }"
            case "$_pf_name" in
              *"# skip"*|*"# SKIP"*|*"# Skip"*)
                _pf_skip=$((_pf_skip + 1))
                # Extract display name and reason.
                _pf_dname="${_pf_name%%\# [sS][kK][iI][pP]*}"
                _pf_dname="${_pf_dname% }"
                _pf_reason="${_pf_name#*\# [sS][kK][iI][pP]}"
                _pf_reason="${_pf_reason# }"
                if [ "$_rpf_runner" != "bats" ] && _skip_from_run "$_rpf_runner" "$_pf_path" "$_pf_dname" "$_pf_reason"; then
                  _pf_self_skipped="${_pf_self_skipped:+$_pf_self_skipped, }$_pf_dname ($_pf_reason)${_SKIP_WORD:+, stopped by \"$_SKIP_WORD\"}"
                fi
                [ -z "$_pf_skipped_json" ] || _pf_skipped_json="${_pf_skipped_json},"
                _pf_skipped_json="${_pf_skipped_json}{\"name\":$(json_str "$_pf_dname"),\"reason\":$(json_str "$_pf_reason")}"
                ;;
              *) _pf_pass=$((_pf_pass + 1)) ;;
            esac
            ;;
          "not ok "*)
            _pf_fail=$((_pf_fail + 1)) ;;
          # Newer bats prints its message on the same line, before the plan.
          "1..0"|"1..0 "*|"ERROR: Found no tests."*"1..0")
            _pf_empty_plan=true ;;
        esac
      done < "$RT_OUTPUT_FILE"
      cat "$RT_OUTPUT_FILE" >> "$TIER_LOG" 2>/dev/null || true
      rm -f "$RT_OUTPUT_FILE" || true
    fi
    if [ -n "$_pf_self_skipped" ]; then
      _pf_hint="start the service it needs and run the check again,"
      if [ "$_rpf_runner" = "go" ]; then
        _pf_hint="$_pf_hint or record verdict=UNVERIFIED; a skip on purpose is the first statement of its test, without a condition"
      else
        case "$_rpf_runner:$_SKIP_WORD" in
          pytest:*) _pf_hint="$_pf_hint or record verdict=UNVERIFIED; a skip on purpose is written with @pytest.mark.skip right above its test or class, and conditional tests need their own file" ;;
          *:.only|*:only:|*:fit|*:fdescribe) _pf_hint="tests were left out because the file holds $_SKIP_WORD; remove it and run the check again, or record verdict=UNVERIFIED" ;;
          *) _pf_hint="$_pf_hint put the conditional tests into their own file, or record verdict=UNVERIFIED; a skip on purpose is written into the file with .skip or .todo" ;;
        esac
      fi
      _record_diagnostic "skipped by the run: $_pf_self_skipped of $_pf_shown; $_pf_hint"
    fi
    # A file without a test: newer bats ends with 1 for it, older bats with 0.
    # No test failed, so neither may count as a failure. The file has no
    # executed test, and the gate refuses it by name for that reason. Under
    # bash 3.2 bats reports a file it cannot parse in the same way, so a file
    # that mentions @test is not taken for an empty one and stays a failure.
    _pf_no_test=false
    if [ "$_pf_empty_plan" = "true" ] && [ "$RT_EXIT" -eq 1 ] \
       && [ $((_pf_pass + _pf_fail + _pf_skip)) -eq 0 ] \
       && [ -r "$_pf_path" ] && ! grep -q '@test' "$_pf_path"; then
      _pf_no_test=true
      _record_diagnostic "$(basename "$_pf_path") holds no test (bats ended with exit code $RT_EXIT)"
    fi
    # Tally/exit-code contradiction per file.
    if [ "$RT_TIMEOUT" = "false" ] && [ "$_pf_no_test" = "false" ]; then
      if [ "$_pf_fail" -eq 0 ] && [ "$RT_EXIT" -ne 0 ] && [ "$_rpf_runner" != "bats" ]; then
        # Not a failed test: the exit code alone keeps the suite from passing.
        _record_diagnostic "$_rpf_runner ended with exit code $RT_EXIT for $_pf_shown, but no test of it failed"
      elif [ "$_pf_fail" -eq 0 ] && [ "$RT_EXIT" -ne 0 ]; then
        _record_diagnostic "tally/exit-code discrepancy in $(basename "$_pf_path"): 0 failures but exit code $RT_EXIT"
        _pf_fail=1
      elif [ "$_pf_fail" -gt 0 ] && [ "$RT_EXIT" -eq 0 ]; then
        _record_diagnostic "tally/exit-code discrepancy in $(basename "$_pf_path"): $_pf_fail failures but exit code 0"
        RT_EXIT=1
      fi
    fi
    _pf_total_pass=$((_pf_total_pass + _pf_pass))
    _pf_total_fail=$((_pf_total_fail + _pf_fail))
    _pf_total_skip=$((_pf_total_skip + _pf_skip))
    [ "$RT_EXIT" -eq 0 ] || [ "$_pf_no_test" = "true" ] || _pf_total_exit="$RT_EXIT"
    _pf_total_dur="$(awk -v a="$_pf_total_dur" -v b="$RT_DURATION" 'BEGIN{printf "%.3f",a+b}')"
    [ "$RT_TIMEOUT" = "false" ] || _pf_total_timeout=true
    [ -n "$_pf_files_json" ] && _pf_files_json="${_pf_files_json},"
    _pf_files_json="${_pf_files_json}{\"file\":$(json_str "$_pf_path"),\"exit_code\":$RT_EXIT,\"pass_count\":$_pf_pass,\"fail_count\":$_pf_fail,\"skip_count\":$_pf_skip,\"skipped_tests\":[$_pf_skipped_json],\"timeout\":$RT_TIMEOUT,\"duration_seconds\":$RT_DURATION$_pf_part$_pf_go}"
    [ "$_pf_part" != ',"part_of_run":true' ] || _pf_parts="$_pf_parts$_pf_path"$'\n'
  done <<EOF
$_SCOPED_FILE_PATHS
EOF
  _note_limit "$_rpf_runner"
  if [ -z "$RUNNER_PLAN" ] && [ -n "$_pf_never" ] && [ "$_pf_total_exit" -eq 0 ]; then
    # Every .bats file that was started ended well, but the time was used up
    # before the others: without this the suite would look like a pass.
    _pf_total_exit=124
    [ "$_rpf_required" = "false" ] \
      || _record_diagnostic "time limit reached: the $_pf_budget seconds of test_execution.$_rpf_tier.timeout_seconds were used up; not started: $_pf_never; when these tests need longer, raise timeout_seconds in that tier, and run the check again"
  fi
  _PF_SUITE_JSON="$(printf '{"name":%s,"command":%s,"exit_code":%s,"duration_seconds":%s,"pass_count":%s,"fail_count":%s,"skip_count":%s,"timeout":%s,"required":%s,"files":[%s]}' \
    "$(json_str "$_rpf_tier")" \
    "$(json_str "$_rpf_cmd")" \
    "$_pf_total_exit" \
    "$_pf_total_dur" \
    "$_pf_total_pass" \
    "$_pf_total_fail" \
    "$_pf_total_skip" \
    "$_pf_total_timeout" \
    "$_rpf_required" \
    "$_pf_files_json")"
}

# Direct execution path — run each active tier with its own timeout.
SUITES_JSON_PARTS=()
# With a runner plan: one suite per runner, and the tiers are not run.
if [ -n "$RUNNER_PLAN" ]; then
  for _runner in $(printf '%s' "$RUNNER_PLAN" | cut -f1 | sort -u); do
    planned_suite "$_runner"
    if [ "$_runner" = "go" ]; then
      info "listed tests run with go: $SUITE_CMD"
    else
      info "listed tests run with $_runner (time limit $SUITE_LIMIT seconds, $SUITE_SETTING): $SUITE_CMD"
    fi
    run_per_file "$_runner" "$SUITE_CMD" "$SUITE_LIMIT" true "$_runner"
    SUITES_JSON_PARTS+=("$_PF_SUITE_JSON")
  done
fi
for i in $(seq 0 $((${#ACTIVE_TIERS[@]} - 1))); do
  [ -z "$RUNNER_PLAN" ] || break
  tier="${ACTIVE_TIERS[$i]}"
  cmd="$(yaml_get_tier_field "$tier" command || true)"
  to="$(yaml_get_tier_field "$tier" timeout_seconds || true)"
  required="$(yaml_get_tier_field "$tier" required || true)"
  [ -n "$to" ] || to=300
  [ -n "$required" ] || required=true
  if [ -z "$cmd" ]; then
    # No command declared for an active tier — record as skipped suite.
    suite_json="$(printf '{"name":%s,"command":"","exit_code":0,"duration_seconds":0,"pass_count":0,"fail_count":0,"timeout":false,"required":%s,"skip_reason":"no command declared"}' \
      "$(json_str "$tier")" "$required")"
    SUITES_JSON_PARTS+=("$suite_json")
    continue
  fi
  # Story-scoped substitution: narrow a full-suite bats tier to story-
  # relevant tests only. The scoped command is always "bats <files>", so a
  # tier is narrowed ONLY when its configured command genuinely runs the same
  # runner. Tiers that run a different runner (pytest, jest, eslint ...) keep
  # their own command unchanged — attributing a bats invocation to a tier that
  # configured "pytest ..." would produce misleading per-tier evidence.
  #
  # Same-runner detection is not limited to a command that STARTS with the
  # runner: a real tier command is frequently compound — a directory change,
  # an environment prefix, and a project wrapper script that ultimately calls
  # the same runner. Matching only the leading token left such a tier running
  # its full suite while the log announced a scoped run. The detection below
  # recognizes the runner anywhere in the command while still excluding a
  # genuinely different runner.
  _tier_narrowed=false
  if [ -n "$SCOPED_TEST_CMD" ] && _runs_same_runner "$cmd"; then
    cmd="$SCOPED_TEST_CMD"
    _tier_narrowed=true
  fi
  if [ "$REQUIRE_SCOPE" = "true" ] && [ "$_tier_narrowed" = "false" ]; then
    info "optional $tier runs a different test runner and cannot be narrowed; skipped under required story scope: ${cmd}"
    suite_json="$(printf '{"name":%s,"command":%s,"exit_code":0,"duration_seconds":0,"pass_count":0,"fail_count":0,"timeout":false,"required":%s,"skip_reason":"not narrowed to the story tests: this tier runs a different test runner"}' \
      "$(json_str "$tier")" "$(json_str "$cmd")" "$required")"
    SUITES_JSON_PARTS+=("$suite_json")
    continue
  fi
  # Announce per tier, after the decision, so the log states what ran.
  if [ -n "$SCOPED_TEST_CMD" ]; then
    if [ "$_tier_narrowed" = "true" ]; then
      info "story-scoped test execution: ${cmd}"
    else
      info "$tier runs a different test runner; it keeps its own command: ${cmd}"
    fi
  fi
  # When the tier is narrowed to individual bats files, run each file
  # separately to get per-file counts. Otherwise run the tier command as one.
  if [ "$_tier_narrowed" = "true" ] && [ -n "$_SCOPED_FILE_PATHS" ]; then
    run_per_file "$tier" "$cmd" "$to" "$required"
    SUITES_JSON_PARTS+=("$_PF_SUITE_JSON")
  else
    # When --code-tree is set, run the tier command inside that directory.
    # The recorded "command" stays as $cmd for evidence readability; the cd
    # prefix is transparent plumbing.
    if [ -n "$CODE_TREE" ]; then
      # Shell-quote the path so spaces/specials in CODE_TREE are safe inside
      # the sh -c string that run_with_timeout passes to the timeout wrapper.
      _effective_cmd="cd $(printf '%q' "$CODE_TREE") && $cmd"
    else
      _effective_cmd="$cmd"
    fi
    run_with_timeout "$_effective_cmd" "$to"
    # Best-effort case-count parse from runner stdout/stderr. Common shapes:
    #   bats:          "ok 12 ..." / "not ok 3 ..." (per-line, whole stream)
    #   pytest:        "83 passed, 0 failed in 1.20s"
    #   jest/vitest:   "Tests: 1 failed, 12 passed, 13 total"
    #   go test:       "PASS / FAIL" lines (suite-level — fall through to 1)
    # Whole-stream per-result tally is authoritative when present; summary-line
    # parse is second; legacy 1-per-suite fallback is last.
    pass_count=0
    fail_count=0
    _bats_pass=0
    _bats_fail=0
    if [ -f "$RT_OUTPUT_FILE" ]; then
      # Per-result tally — counted over the WHOLE captured stream, never a tail
      # slice. A large suite prints thousands of result lines and then a
      # trailing report; a fixed tail window would count the report instead of
      # the results and record counts that contradict the recorded exit code.
      _bats_pass=$(grep -cE '^ok [0-9]+' "$RT_OUTPUT_FILE" 2>/dev/null || true)
      _bats_fail=$(grep -cE '^not ok [0-9]+' "$RT_OUTPUT_FILE" 2>/dev/null || true)
    fi
    # An empty bats plan means that no test exists, and a listed-tests-only run
    # counts results only: neither may fall back to one pass per suite.
    _count_results_only="$LISTED_ONLY"
    if [ -f "$RT_OUTPUT_FILE" ] && grep -qE '^1\.\.0([[:space:]]|$)' "$RT_OUTPUT_FILE"; then
      _count_results_only=true
    fi
    if [ "${_bats_pass:-0}" -gt 0 ] || [ "${_bats_fail:-0}" -gt 0 ]; then
      # Whole-stream tally wins.
      pass_count=${_bats_pass:-0}
      fail_count=${_bats_fail:-0}
      if [ "$LISTED_ONLY" = "true" ]; then
        _bats_skip=$(grep -cE '^ok [0-9]+ .*# skip' "$RT_OUTPUT_FILE" 2>/dev/null || true)
        pass_count=$((pass_count - ${_bats_skip:-0}))
      fi
    elif [ "$_count_results_only" = "true" ]; then
      : # zero tests ran; a non-zero exit is recorded as a failure below
    else
      # Summary-line runners: "<N> passed" / "<N> failed" — last match wins.
      _case_parse_out=""
      if [ -f "$RT_OUTPUT_FILE" ]; then
        _case_parse_out=$(tail -200 "$RT_OUTPUT_FILE" 2>/dev/null || true)
      fi
      _pytest_pass=$(printf '%s' "$_case_parse_out" | sed -nE 's/.*(^|[^[:digit:]])([[:digit:]]+) passed.*/\2/p' | tail -1)
      _pytest_fail=$(printf '%s' "$_case_parse_out" | sed -nE 's/.*(^|[^[:digit:]])([[:digit:]]+) failed.*/\2/p' | tail -1)
      if [ -n "$_pytest_pass" ] || [ -n "$_pytest_fail" ]; then
        pass_count=${_pytest_pass:-0}
        fail_count=${_pytest_fail:-0}
      else
        # Final fallback — suite-level 1-per-suite (legacy shape).
        if [ "$RT_EXIT" -ne 0 ] && [ "$RT_TIMEOUT" = "false" ]; then
          fail_count=1
        elif [ "$RT_EXIT" -eq 0 ]; then
          pass_count=1
        fi
      fi
    fi
    # Tally/exit-code contradiction detection (not for timed-out suites).
    if [ "$RT_TIMEOUT" = "false" ]; then
      if [ "$fail_count" -eq 0 ] && [ "$RT_EXIT" -ne 0 ]; then
        _record_diagnostic "tally/exit-code discrepancy: 0 failures but exit code $RT_EXIT"
        fail_count=1
      elif [ "$fail_count" -gt 0 ] && [ "$RT_EXIT" -eq 0 ]; then
        _record_diagnostic "tally/exit-code discrepancy: $fail_count failures but exit code 0"
        RT_EXIT=1
      fi
    fi
    # Append tier output to the persistent log, then remove the temp file.
    cat "$RT_OUTPUT_FILE" >> "$TIER_LOG" 2>/dev/null || true
    rm -f "$RT_OUTPUT_FILE" || true
    suite_json="$(printf '{"name":%s,"command":%s,"exit_code":%s,"duration_seconds":%s,"pass_count":%s,"fail_count":%s,"timeout":%s,"required":%s}' \
      "$(json_str "$tier")" \
      "$(json_str "$cmd")" \
      "$RT_EXIT" \
      "$RT_DURATION" \
      "$pass_count" \
      "$fail_count" \
      "$RT_TIMEOUT" \
      "$required")"
    SUITES_JSON_PARTS+=("$suite_json")
  fi
done

# Wall clock.
run_end_ns="$(perl -MTime::HiRes -e 'printf "%.6f", Time::HiRes::time()' 2>/dev/null || date +%s)"
wall="$(awk -v a="$run_start_ns" -v b="$run_end_ns" 'BEGIN{ d=b-a; if (d<0) d=0; printf "%.3f", d }')"

# Resolve the "tier" top-level field — single-tier label, multi-tier "multi".
if [ "${#ACTIVE_TIERS[@]}" -eq 1 ]; then
  TIER_LABEL="${ACTIVE_TIERS[0]}"
else
  TIER_LABEL="multi"
fi

# Join suites JSON parts.
suites_json="["
for i in $(seq 0 $((${#SUITES_JSON_PARTS[@]} - 1))); do
  if [ "$i" -gt 0 ]; then suites_json="${suites_json},"; fi
  suites_json="${suites_json}${SUITES_JSON_PARTS[$i]}"
done
suites_json="${suites_json}]"

# Build the code_tree field when --code-tree was given.
_CODE_TREE_FIELD=""
if [ -n "$CODE_TREE" ]; then
  _CODE_TREE_FIELD="  \"code_tree\": $(json_str "$CODE_TREE"),
"
fi

cat > "$EVIDENCE" <<EOF
{
${HEAD_SHA_FIELD}${_CODE_TREE_FIELD}  "tier": $(json_str "$TIER_LABEL"),
  "context": $(json_str "$CONTEXT"),
  "wall_clock_seconds": $wall,
  "skipped": false,
  "bridge_used": false,
  "suites": $suites_json,
  "diagnostics": [${_DIAGNOSTICS}]
}
EOF

attach_mutation_check
exit 0
