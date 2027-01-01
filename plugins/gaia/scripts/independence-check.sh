#!/usr/bin/env bash
# independence-check.sh — concurrent sprint independence checker
#
# Evaluates independence rules between a candidate sprint and all active
# sprints to determine whether the candidate can safely activate.
#
# Rules implemented by this script:
#   (a) No transitive dependency edge between candidate and active sprint
#       stories (BFS on the direction-agnostic depends_on/blocks adjacency).
#   (b) No shared epics between sprints (excluding catch-all epics).
#
# Rules (c) and (d) — touch-set overlap — are added by a sibling story.
#
# CLI:
#   independence-check.sh --candidate <sprint_id> [--active <id>[,<id>...]]
#
# When --active is omitted, active sprints are discovered from the
# per-sprint state files.
#
# Exit codes:
#   0 — PASS (per-comparison PASS lines on stdout; nothing on stderr)
#   1 — FAIL (per-comparison lines on stdout; FAIL lines on stderr;
#         fail-closed diagnostics on both stdout and stderr)
#
# Bash 3.2 compatible (macOS default). No local -A, mapfile, readarray.

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="independence-check.sh"

# Resolve script directory for sourcing siblings.
_IC_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source catch-all flag parser (exposes catch_all_epics).
# shellcheck source=lib/catch-all-flag.sh
. "${_IC_SCRIPT_DIR}/lib/catch-all-flag.sh"
# shellcheck source=lib/migrate-items-to-stories.sh
. "${_IC_SCRIPT_DIR}/lib/migrate-items-to-stories.sh"

# Source story file resolver (exposes resolve_story_file).
# shellcheck source=resolve-story-file.sh
. "${_IC_SCRIPT_DIR}/resolve-story-file.sh"

# Source touch-set sanitizer (denylist, containment, read helpers).
# shellcheck source=lib/touch-set-sanitizer.sh
. "${_IC_SCRIPT_DIR}/lib/touch-set-sanitizer.sh"

# Source exec-with-timeout (timeout cascade).
# shellcheck source=lib/exec-with-timeout.sh
. "${_IC_SCRIPT_DIR}/lib/exec-with-timeout.sh"

# ---------------------------------------------------------------------------
# Globals
# ---------------------------------------------------------------------------
_IC_CANDIDATE=""
_IC_ACTIVE_LIST=""      # comma-separated or empty (discover)
_IC_OVERLAY_FILES=""    # newline-separated overlay file paths
_IC_SKIP_KEY_SPRINT=""  # "key:sprint_id" — skip this key in comparisons
                        # involving that sprint (carry-over in flight, R77)
_IC_CANDIDATE_STORIES="" # comma-separated story keys for carry-over mode
_IC_FROM_SPRINT=""       # source sprint in carry-over mode (excluded from checks)

# Project root for file resolution.
_IC_PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-.}}}"

# Path constants (PROJECT_ROOT-relative). Named so no bare .gaia/ literal
# appears in executable code (satisfies the no-bare-gaia-path lint).
_IC_GAIA_DIR=".gaia"
_IC_CONFIG_REL="${_IC_GAIA_DIR}/config/project-config.yaml"
_IC_PLANNING_DEFAULT="${_IC_GAIA_DIR}/artifacts/planning-artifacts"
_IC_TEST_DEFAULT="${_IC_GAIA_DIR}/artifacts/test-artifacts"

# Cached config output (set once in main before any resolver call).
_IC_CONFIG_TEXT=""
_IC_CONFIG_RC=""

# Temp directory for graph data (set in main, cleaned on exit).
_IC_TMPDIR=""
# Cache staging directory (set in _ic_run_rules_cd, cleaned on exit).
_IC_CACHE_STAGE=""
_ic_cleanup() {
  [ -z "$_IC_CACHE_STAGE" ] || rm -rf "$_IC_CACHE_STAGE" 2>/dev/null || true
  [ -z "$_IC_TMPDIR" ] || rm -rf "$_IC_TMPDIR" 2>/dev/null || true
}
_ic_cleanup_exit() { _ic_cleanup; exit 1; }
trap '_ic_cleanup' EXIT
trap '_ic_cleanup_exit' INT TERM

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

_ic_die() {
  local msg="$1"
  local diag="FAIL indeterminate: $msg"
  printf '%s\n' "$diag"
  printf '%s\n' "$diag" >&2
  exit 1
}

_ic_usage() {
  cat <<'USAGE'
Usage: independence-check.sh --candidate <sprint_id> [--active <id>[,<id>...]]
       independence-check.sh --candidate <to_sprint> --candidate-stories <k1,k2,...>
                             [--from-sprint <src>] [--active <id>[,<id>...]]

Options:
  --candidate <id>           Sprint to check against (required)
  --candidate-stories <keys> Carry-over mode: check these story keys (not the
                             full candidate sprint) against all active sprints
  --from-sprint <id>         Source sprint to exclude from the comparison set
  --active <id>[,<id>]       Active sprints to check against (discovered if omitted)
  -h, --help                 Show this help

Carry-over mode (--candidate-stories) checks a set of stories for safe
carry-over into the candidate sprint. The comparison set is every active
sprint other than --from-sprint (including --candidate when active).
Per-key results: PASS or FAIL with rule (a)...(d) diagnostics.
USAGE
  exit 0
}

# ---------------------------------------------------------------------------
# Parse CLI
# ---------------------------------------------------------------------------
_ic_parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --candidate) _IC_CANDIDATE="${2:-}"; shift 2 ;;
      --candidate-stories) _IC_CANDIDATE_STORIES="${2:-}"; shift 2 ;;
      --from-sprint) _IC_FROM_SPRINT="${2:-}"; shift 2 ;;
      --active)    _IC_ACTIVE_LIST="${2:-}"; shift 2 ;;
      --overlay)
        _IC_OVERLAY_FILES="${_IC_OVERLAY_FILES}${_IC_OVERLAY_FILES:+
}${2:-}"
        shift 2 ;;
      --skip-key-in-sprint) _IC_SKIP_KEY_SPRINT="${2:-}"; shift 2 ;;
      -h|--help)   _ic_usage ;;
      *)           printf '%s: unknown option: %s\n' "$SCRIPT_NAME" "$1" >&2; exit 2 ;;
    esac
  done
  if [ -z "$_IC_CANDIDATE" ]; then
    printf '%s: --candidate is required\n' "$SCRIPT_NAME" >&2
    exit 2
  fi
}

# ---------------------------------------------------------------------------
# Resolve sprint state file via sprint-state.sh resolve-file
# ---------------------------------------------------------------------------
_ic_resolve_state_file() {
  local sprint_id="$1"
  local sprint_state_sh="${_IC_SCRIPT_DIR}/sprint-state.sh"
  local result
  result="$(PROJECT_ROOT="$_IC_PROJECT_ROOT" \
            CLAUDE_PROJECT_ROOT="$_IC_PROJECT_ROOT" \
            "$sprint_state_sh" resolve-file --sprint "$sprint_id" 2>/dev/null)" || {
    _ic_die "unable to read dependency structure"
  }
  if [ ! -f "$result" ]; then
    _ic_die "unable to read dependency structure"
  fi
  printf '%s' "$result"
}

# _ic_sibling_state_file <known_file> <known_id> <sprint_id>
#   Print the state file of <sprint_id> without a further sprint-state.sh
#   call, or return 1 when that call is needed. <known_file> is its answer
#   for <known_id>. When that is a per-sprint file, the file of another
#   sprint lies beside it. Everything else is left to sprint-state.sh: a
#   single-file layout, an id or a path it may refuse, a file that is not
#   there or not readable, and a file with an old "items" block, which it
#   rewrites.
_ic_sibling_state_file() {
  local LC_ALL=C known="$1" known_id="$2" id="$3" file text
  [ "${known##*/}" = "sprint-status-${known_id}.yaml" ] || return 1
  case "$id" in ''|[!A-Za-z0-9]*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  file="${known%/*}/sprint-status-${id}.yaml"
  [ "${#file}" -le "${GAIA_PATH_MAX:-1024}" ] 2>/dev/null || return 1
  [ -f "$file" ] && [ -r "$file" ] || return 1
  { text="$(< "$file")"; } 2>/dev/null
  case $'\n'"$text" in *$'\n'items*) return 1 ;; esac
  printf '%s' "$file"
}

# ---------------------------------------------------------------------------
# Discover active sprints from per-sprint state files
# ---------------------------------------------------------------------------
_ic_discover_active_sprints() {
  local state_dir="${_IC_PROJECT_ROOT:+${_IC_PROJECT_ROOT%/}/}.gaia/state"
  if [ ! -d "$state_dir" ]; then
    _ic_die "unable to read dependency structure"
  fi
  local active_ids=""
  local f
  for f in "${state_dir}"/sprint-status-*.yaml; do
    [ -f "$f" ] || continue
    case "$f" in *.lock|*.result) continue ;; esac
    local sid="" st=""
    sid="$(awk '/^sprint_id:[[:space:]]*/ {
        v = $0; sub(/^sprint_id:[[:space:]]*/, "", v)
        gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
        print v; exit
      }' "$f" 2>/dev/null)" || continue
    st="$(awk '/^status:[[:space:]]*/ {
        v = $0; sub(/^status:[[:space:]]*/, "", v)
        gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
        print v; exit
      }' "$f" 2>/dev/null)" || continue
    if [ "$st" = "active" ] && [ "$sid" != "$_IC_CANDIDATE" ]; then
      if [ -n "$active_ids" ]; then
        active_ids="${active_ids},${sid}"
      else
        active_ids="$sid"
      fi
    fi
  done
  printf '%s' "$active_ids"
}

# ---------------------------------------------------------------------------
# Read story keys from a per-sprint state file.  One key per line.
# ---------------------------------------------------------------------------
_ic_read_sprint_keys() {
  local state_file="$1"
  if [ ! -r "$state_file" ]; then
    _ic_die "unable to read dependency structure"
  fi
  read_stories_or_items "$state_file" | cut -f1
}

# ---------------------------------------------------------------------------
# Parse a single story file's YAML frontmatter.
# Emits to stdout (TSV):  TYPE\tKEY\tVALUE
#   TYPE = depends_on | blocks | epic | fm_closed
# fm_closed is "yes" when the closing --- is found, "no" otherwise.
# ---------------------------------------------------------------------------
_ic_parse_story_frontmatter() {
  local story_file="$1"
  awk '
    BEGIN { in_fm = 0; started = 0; field = ""; closed = 0 }
    /^---[[:space:]]*$/ {
      if (!started) { started = 1; in_fm = 1; next }
      else { closed = 1; exit }
    }
    !in_fm { next }

    /^depends_on:[[:space:]]*$/ { field = "depends_on"; next }
    /^depends_on:[[:space:]]*\[/ {
      line = $0
      sub(/^depends_on:[[:space:]]*\[/, "", line)
      sub(/\][[:space:]]*$/, "", line)
      n = split(line, items, /[[:space:]]*,[[:space:]]*/)
      for (i = 1; i <= n; i++) {
        v = items[i]
        gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
        if (v != "") printf "depends_on\t%s\n", v
      }
      field = ""
      next
    }
    /^blocks:[[:space:]]*$/ { field = "blocks"; next }
    /^blocks:[[:space:]]*\[/ {
      line = $0
      sub(/^blocks:[[:space:]]*\[/, "", line)
      sub(/\][[:space:]]*$/, "", line)
      n = split(line, items, /[[:space:]]*,[[:space:]]*/)
      for (i = 1; i <= n; i++) {
        v = items[i]
        gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
        if (v != "") printf "blocks\t%s\n", v
      }
      field = ""
      next
    }
    /^epic:[[:space:]]*/ {
      v = $0
      sub(/^epic:[[:space:]]*/, "", v)
      gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
      printf "epic\t%s\n", v
      field = ""
      next
    }

    field != "" && /^[[:space:]]*-[[:space:]]/ {
      v = $0
      sub(/^[[:space:]]*-[[:space:]]*/, "", v)
      gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
      if (v != "") printf "%s\t%s\n", field, v
      next
    }
    field != "" && /^[^[:space:]]/ { field = "" }
    field != "" && /^[[:space:]]/ && !/^[[:space:]]*-/ { field = "" }

    END { printf "fm_closed\t%s\n", (closed ? "yes" : "no") }
  ' "$story_file"
}

# ---------------------------------------------------------------------------
# Batch-resolve story files via a single find pass.
# Writes KEY<TAB>PATH to the given output file.
# ---------------------------------------------------------------------------
_ic_batch_resolve_story_files() {
  local keys_file="$1" out_file="$2"
  local impl_root="${IMPLEMENTATION_ARTIFACTS:-${_IC_PROJECT_ROOT:+${_IC_PROJECT_ROOT%/}/}.gaia/artifacts/implementation-artifacts}"
  : > "$out_file"
  if [ ! -d "$impl_root" ]; then return 1; fi

  # Single find + awk: find all story.md files and extract the key prefix
  # from the parent directory name.
  find "$impl_root" -name 'story.md' -type f 2>/dev/null | \
    awk -F'/' -v kf="$keys_file" '
    BEGIN {
      while ((getline line < kf) > 0) { if (line != "") wanted[line] = 1 }
      close(kf)
    }
    {
      path = $0
      # Skip legacy stories/ paths.
      if (index(path, "/stories/") > 0) next
      # Parent dir is the second-to-last component.
      n = split(path, parts, "/")
      if (n < 2) next
      dir = parts[n-1]
      # Extract key prefix: everything before the first "-" that ends the
      # story-key pattern (E<n>-S<n>). Key format: E<digits>-S<digits>.
      # The dir is KEY-slug, so split on first "-" after the S<digits> part.
      if (match(dir, /^E[0-9]+-S[0-9]+/) > 0) {
        key = substr(dir, RSTART, RLENGTH)
        if (key in wanted && !(key in found)) {
          printf "%s\t%s\n", key, path
          found[key] = 1
        }
      }
    }
  ' > "$out_file"
}

# ---------------------------------------------------------------------------
# Check if a key is "known" (row in epics-and-stories.md, epic shard, or
# resolvable story file).
# ---------------------------------------------------------------------------
_ic_is_known_key() {
  local key="$1" epics_file="$2" shards_dir="$3"
  if [ -f "$epics_file" ] && /usr/bin/grep -Fwq -- "$key" "$epics_file" 2>/dev/null; then
    return 0
  fi
  if [ -n "$shards_dir" ] && [ -d "$shards_dir" ]; then
    if /usr/bin/grep -rFwq -- "$key" "$shards_dir" 2>/dev/null; then
      return 0
    fi
  fi
  if resolve_story_file "$key" >/dev/null 2>&1; then
    return 0
  fi
  return 1
}

# _ic_keys_not_in_files <keys_file>
#   Read file names on stdin, one per line. Print the keys of <keys_file>
#   that occur in none of these files as a whole word (the rule of
#   grep -Fw). Every key must have the form E<digits>-S<digits>.
#   The files are read once, whatever the number of keys.
_ic_keys_not_in_files() {
  awk -v kf="$1" '
    BEGIN { while ((getline k < kf) > 0) if (k != "") want[k] = 1; close(kf) }
    {
      fn = $0
      while ((getline ln < fn) > 0) {
        before = ""
        while (match(ln, /E[0-9]+-S[0-9]+/)) {
          k = substr(ln, RSTART, RLENGTH)
          if (RSTART > 1) before = substr(ln, RSTART - 1, 1)
          ln = substr(ln, RSTART + RLENGTH)
          if ((k in want) && before !~ /[[:alnum:]_]/ && substr(ln, 1, 1) !~ /[[:alnum:]_]/)
            delete want[k]
          before = "0"
        }
      }
      close(fn)
    }
    END { for (k in want) print k }
  '
}

# _ic_keys_without_story_file <keys_file>
#   Print the keys of <keys_file> for which resolve_story_file finds no
#   story file or more than one. Same three layouts, same precedence, but
#   one search of the folder for all keys.
_ic_keys_without_story_file() {
  local keys_file="$1" impl_root flat
  impl_root="$(_resolve_story_root)"
  if [ ! -d "$impl_root" ]; then
    cat "$keys_file"
    return 0
  fi
  {
    for flat in "$impl_root"/E*-S*-*.md; do
      [ -f "$flat" ] || continue
      flat="${flat##*/}"
      printf 'flat/%s\0' "$flat"
    done
    find "$impl_root" -type f \( -path "${impl_root%/}/epic-*/E*-S*-*/story.md" \
      -o -path "*/stories/E*-S*-*.md" \) -print0 2>/dev/null || true
  } | tr '\n\000' '\001\n' | awk -F/ -v kf="$keys_file" '
    function key_of(name) {
      return match(name, /^E[0-9]+-S[0-9]+-/) ? substr(name, 1, RLENGTH - 1) : ""
    }
    BEGIN { while ((getline k < kf) > 0) if (k != "") want[k] = 1; close(kf) }
    $1 == "flat" && NF == 2 { flat[key_of($2)]++; next }
    $NF == "story.md" { if (index($0, "/stories/") == 0) perstory[key_of($(NF - 1))]++; next }
    $(NF - 1) == "stories" { nested[key_of($NF)]++ }
    END {
      for (k in want) {
        n = perstory[k] ? perstory[k] : (nested[k] ? nested[k] : flat[k])
        if (n != 1) print k
      }
    }
  '
}

# ---------------------------------------------------------------------------
# Resolve epics file and shards directory paths.
# ---------------------------------------------------------------------------
_ic_resolve_planning_paths() {
  local planning_dir="" resolved_root=""
  if [ "$_IC_CONFIG_RC" -ne 0 ] 2>/dev/null; then
    printf 'FAIL indeterminate: config resolver failed (exit %d)\n' "$_IC_CONFIG_RC" >&2
    return 1
  fi
  if [ -n "$_IC_CONFIG_TEXT" ]; then
    # Decode shell_escape's '\'' sequences.
    local _line _q="'" _esc="'\\''";
    _line="$(/usr/bin/grep "^project_root=" <<< "$_IC_CONFIG_TEXT")" || _line=""
    resolved_root="${_line#project_root=}"
    resolved_root="${resolved_root#\'}"; resolved_root="${resolved_root%\'}"
    resolved_root="${resolved_root//"$_esc"/$_q}"
    _line="$(/usr/bin/grep "^planning_artifacts=" <<< "$_IC_CONFIG_TEXT")" || _line=""
    planning_dir="${_line#planning_artifacts=}"
    planning_dir="${planning_dir#\'}"; planning_dir="${planning_dir%\'}"
    planning_dir="${planning_dir//"$_esc"/$_q}"
  fi
  # Fail closed on values truncated by a newline in the path.
  if [ -n "$_IC_CONFIG_TEXT" ]; then
    local _bad_line
    _bad_line="$(/usr/bin/grep -v "^[a-zA-Z_][a-zA-Z0-9_.]*=" <<< "$_IC_CONFIG_TEXT" | head -1)" || _bad_line=""
    if [ -n "$_bad_line" ]; then
      printf 'FAIL indeterminate: resolver output contains a malformed line (possible newline in path): %s\n' \
        "$_bad_line" >&2
      return 1
    fi
  fi

  if [ -z "$planning_dir" ]; then
    planning_dir="${_IC_PROJECT_ROOT:+${_IC_PROJECT_ROOT%/}/}.gaia/artifacts/planning-artifacts"
  fi

  # Resolve to physical paths for symlink/alias-safe comparison.
  if [ -n "$resolved_root" ] && [ -d "$resolved_root" ]; then
    resolved_root="$(cd "$resolved_root" 2>/dev/null && pwd -P)" || true
  fi
  if [ -n "$planning_dir" ] && [ -d "$planning_dir" ]; then
    planning_dir="$(cd "$planning_dir" 2>/dev/null && pwd -P)" || true
  fi

  # Outside-root planning dirs: keep reading the configured dir for the
  # epics file (the classification skip is handled by _ic_resolve_artifact_dirs).

  printf '%s\t%s' "${planning_dir}/epics-and-stories.md" "${planning_dir}/epics"
}

# An awk pass over two files tells them apart by name (FILENAME == ARGV[1]),
# never by NR == FNR: with an empty first file that holds for the second file
# too, which is then read as the first one, and nothing is left to compare.

# ---------------------------------------------------------------------------
# Rules (c)/(d) helpers — touch-set overlap and planning-artifact exclusivity
# ---------------------------------------------------------------------------

# Default glob expansion timeout (seconds).
_IC_GLOB_TIMEOUT_DEFAULT=3

# _ic_validate_glob_timeout
#   Validate GAIA_INDEPENDENCE_GLOB_TIMEOUT. Returns the timeout in seconds.
_ic_validate_glob_timeout() {
  local t="${GAIA_INDEPENDENCE_GLOB_TIMEOUT:-$_IC_GLOB_TIMEOUT_DEFAULT}"
  case "$t" in
    ''|*[!0-9]*) t="$_IC_GLOB_TIMEOUT_DEFAULT" ;;
  esac
  if [ "$t" -le 0 ] 2>/dev/null; then
    t="$_IC_GLOB_TIMEOUT_DEFAULT"
  fi
  printf '%s' "$t"
}

# _ic_has_field <story_file> <field_name>
#   Returns 0 if the YAML frontmatter field exists, 1 if absent.
_ic_has_field() {
  local story_file="$1" field="$2"
  awk -v f="$field" '
    BEGIN { in_fm=0; started=0 }
    /^---[[:space:]]*$/ {
      if (!started) { started=1; in_fm=1; next }
      else { exit }
    }
    !in_fm { next }
    {
      # Match field name at start of line (not indented, not commented).
      pat = "^" f ":"
      if ($0 ~ pat) { found=1; exit }
    }
    END { exit (found ? 0 : 1) }
  ' "$story_file"
}

# _ic_read_array_values <story_file> <field_name>
#   Read a YAML array field values, one per line. Handles both flow arrays
#   ([a, b]) and block arrays (- a\n- b).
_ic_read_array_values() {
  local story_file="$1" field="$2"
  awk -v f="$field" '
    BEGIN { in_fm=0; started=0; in_field=0 }
    /^---[[:space:]]*$/ {
      if (!started) { started=1; in_fm=1; next }
      else { exit }
    }
    !in_fm { next }

    # Match the target field.
    {
      pat = "^" f ":[[:space:]]*"
      if ($0 ~ pat) {
        line = $0
        sub(pat, "", line)
        # Check for inline flow array: [val1, val2]
        if (match(line, /^\[/)) {
          sub(/^\[/, "", line)
          sub(/\][[:space:]]*$/, "", line)
          n = split(line, items, /[[:space:]]*,[[:space:]]*/)
          for (i = 1; i <= n; i++) {
            v = items[i]
            gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
            if (v != "") print v
          }
        }
        # Else: could be empty line (block array follows) or bare scalar.
        in_field = 1
        next
      }
    }

    # Block array items.
    in_field && /^[[:space:]]*-[[:space:]]/ {
      v = $0
      sub(/^[[:space:]]*-[[:space:]]*/, "", v)
      gsub(/^["'"'"'[:space:]]+|["'"'"'[:space:]]+$/, "", v)
      if (v != "") print v
      next
    }
    # End of block array.
    in_field && /^[^[:space:]-]/ { in_field=0 }
    in_field && /^[[:space:]]/ && !/^[[:space:]]*-/ { in_field=0 }
  ' "$story_file"
}

# _ic_is_literal <entry>
#   Returns 0 if entry has no unescaped glob metacharacters (* ? [).
#   Backslash-escaped metacharacters do not count.
_ic_is_literal() {
  local val="$1"
  local i=0 ch len
  len="${#val}"
  while [ "$i" -lt "$len" ]; do
    ch="${val:$i:1}"
    case "$ch" in
      \\)
        # Skip the next character (it is escaped).
        i=$((i + 2))
        continue
        ;;
      '*'|'?'|'[')
        return 1
        ;;
    esac
    i=$((i + 1))
  done
  return 0
}

# _ic_unescape <entry>
#   Remove backslash escapes from \*, \?, \[, \]. Prints result.
_ic_unescape() {
  local val="$1"
  local out="" i=0 ch next_ch len
  len="${#val}"
  while [ "$i" -lt "$len" ]; do
    ch="${val:$i:1}"
    if [ "$ch" = "\\" ] && [ $((i + 1)) -lt "$len" ]; then
      next_ch="${val:$((i+1)):1}"
      case "$next_ch" in
        '*'|'?'|'['|']')
          out="${out}${next_ch}"
          i=$((i + 2))
          continue
          ;;
      esac
    fi
    out="${out}${ch}"
    i=$((i + 1))
  done
  printf '%s' "$out"
}

# _ic_glob_prefix <entry>
#   Extract the literal prefix up to the first unescaped metacharacter,
#   then remove the trailing path segment.
#   e.g. "gaia-public/plugins/gaia/scripts/*.sh"
#     → "gaia-public/plugins/gaia/scripts/"
_ic_glob_prefix() {
  local val="$1"
  local prefix="" i=0 ch len
  len="${#val}"
  while [ "$i" -lt "$len" ]; do
    ch="${val:$i:1}"
    case "$ch" in
      \\)
        prefix="${prefix}${ch}${val:$((i+1)):1}"
        i=$((i + 2))
        continue
        ;;
      '*'|'?'|'[')
        break
        ;;
    esac
    prefix="${prefix}${ch}"
    i=$((i + 1))
  done
  # Remove trailing path segment (everything after last /).
  case "$prefix" in
    */*) prefix="${prefix%/*}/" ;;
    *)   prefix="" ;;
  esac
  printf '%s' "$prefix"
}

# _ic_path_matches_glob <literal_path> <glob_pattern>
#   Returns 0 if literal_path matches the glob pattern using find -path
#   semantics. Uses a case statement for simple patterns.
_ic_path_matches_glob() {
  local literal="$1" pattern="$2"
  # shellcheck disable=SC2254
  case "$literal" in
    $pattern) return 0 ;;
  esac
  return 1
}

# _expand_globs <patterns_file> <project_root> <output_file>
#   Expand all glob patterns via a single find traversal of project_root.
#   Each line in patterns_file is a PROJECT_ROOT-relative glob.
#   Writes matched paths (PROJECT_ROOT-relative) to output_file.
_expand_globs() {
  local patterns_file="$1" project_root="$2" output_file="$3"
  local timeout_s
  timeout_s="$(_ic_validate_glob_timeout)"

  : > "$output_file"

  # One argument per pattern; find gets each pattern as plain text.
  local pr="${project_root%/}" pattern
  local find_args=()
  while IFS= read -r pattern || [ -n "$pattern" ]; do
    [ -n "$pattern" ] || continue
    if [ "${#find_args[@]}" -gt 0 ]; then
      find_args+=(-o)
    fi
    find_args+=(-path "$pr/$pattern")
  done < "$patterns_file"

  if [ "${#find_args[@]}" -eq 0 ]; then
    # No patterns to expand.
    return 0
  fi

  local rc=0
  local find_stderr="${output_file}.stderr"
  exec_with_timeout "$timeout_s" find "$pr" \
    -name .git -prune -o \
    -name node_modules -prune -o \
    -path "$pr/.gaia-worktrees" -prune -o \
    \( "${find_args[@]}" \) -print \
    > "$output_file" 2>"$find_stderr" || rc=$?

  # Fail closed on find permission errors (partial expansion is unsafe).
  if [ "$rc" -eq 0 ] && [ -s "$find_stderr" ]; then
    if /usr/bin/grep -qi 'permission denied' "$find_stderr" 2>/dev/null; then
      rm -f "$find_stderr"
      return 1
    fi
  fi
  rm -f "$find_stderr"

  # Strip PROJECT_ROOT prefix from each result line.
  if [ -s "$output_file" ]; then
    local tmp_strip="${output_file}.strip"
    local pr_prefix="${project_root%/}/"
    sed "s|^${pr_prefix}||" "$output_file" > "$tmp_strip"
    mv -f "$tmp_strip" "$output_file"
  fi

  return "$rc"
}

# _ic_resolve_artifact_dirs
#   Resolve planning_artifacts and test_artifacts via resolve-config.sh.
#   Prints: planning_dir<TAB>test_dir
_ic_resolve_artifact_dirs() {
  local planning_dir="" test_dir="" resolved_root=""

  if [ "$_IC_CONFIG_RC" -ne 0 ] 2>/dev/null; then
    printf 'FAIL indeterminate: config resolver failed (exit %d)\n' "$_IC_CONFIG_RC" >&2
    return 1
  fi
  if [ -n "$_IC_CONFIG_TEXT" ]; then
    # Extract key='value' lines and decode shell_escape's '\'' sequences.
    local _line _q="'" _esc="'\\''";
    _line="$(/usr/bin/grep "^project_root=" <<< "$_IC_CONFIG_TEXT")" || _line=""
    resolved_root="${_line#project_root=}"
    resolved_root="${resolved_root#\'}"; resolved_root="${resolved_root%\'}"
    resolved_root="${resolved_root//"$_esc"/$_q}"
    _line="$(/usr/bin/grep "^planning_artifacts=" <<< "$_IC_CONFIG_TEXT")" || _line=""
    planning_dir="${_line#planning_artifacts=}"
    planning_dir="${planning_dir#\'}"; planning_dir="${planning_dir%\'}"
    planning_dir="${planning_dir//"$_esc"/$_q}"
    _line="$(/usr/bin/grep "^test_artifacts=" <<< "$_IC_CONFIG_TEXT")" || _line=""
    test_dir="${_line#test_artifacts=}"
    test_dir="${test_dir#\'}"; test_dir="${test_dir%\'}"
    test_dir="${test_dir//"$_esc"/$_q}"
  fi
  # Fail closed on values truncated by a newline in the path.
  if [ -n "$_IC_CONFIG_TEXT" ]; then
    local _bad_line
    _bad_line="$(/usr/bin/grep -v "^[a-zA-Z_][a-zA-Z0-9_.]*=" <<< "$_IC_CONFIG_TEXT" | head -1)" || _bad_line=""
    if [ -n "$_bad_line" ]; then
      printf 'FAIL indeterminate: resolver output contains a malformed line (possible newline in path): %s\n' \
        "$_bad_line" >&2
      return 1
    fi
  fi

  # Fail closed on malformed values: non-absolute → resolver error.
  local _v
  for _v in "$resolved_root" "$planning_dir" "$test_dir"; do
    [ -z "$_v" ] && continue
    case "$_v" in /*) ;; *)
      printf 'ERROR: parsed value is not absolute: %s\n' "$_v" >&2; return 1 ;;
    esac
  done

  # Resolve both sides to physical paths (pwd -P) so /tmp vs /private/tmp
  # and symlinked roots compare correctly.
  _ic_to_phys() {
    local _p="$1"
    [ -z "$_p" ] && return 0
    if [ -d "$_p" ]; then
      (cd "$_p" 2>/dev/null && pwd -P) || printf '%s' "$_p"
    else
      # Path doesn't exist yet: resolve the nearest existing parent.
      local _parent _base
      _parent="$(dirname "$_p")"
      _base="$(basename "$_p")"
      if [ -d "$_parent" ]; then
        printf '%s/%s' "$(cd "$_parent" 2>/dev/null && pwd -P)" "$_base"
      else
        printf '%s' "$_p"
      fi
    fi
  }
  resolved_root="$(_ic_to_phys "$resolved_root")"
  planning_dir="$(_ic_to_phys "$planning_dir")"
  test_dir="$(_ic_to_phys "$test_dir")"

  # Make relative to the resolver's project_root.
  # Outside-root absolute dirs: WARN and skip classification for that dir
  # (touch-sets are project-relative so they can never match an outside dir).
  if [ -n "$resolved_root" ]; then
    local _root_prefix="${resolved_root%/}/"
    case "$planning_dir" in
      "${_root_prefix}"*) planning_dir="${planning_dir#"$_root_prefix"}" ;;
      /*) printf 'WARNING: planning_artifacts %s is outside project_root %s; planning-artifact rule skipped for this dir\n' "$planning_dir" "$resolved_root" >&2
          planning_dir="" ;;
    esac
    case "$test_dir" in
      "${_root_prefix}"*) test_dir="${test_dir#"$_root_prefix"}" ;;
      /*) printf 'WARNING: test_artifacts %s is outside project_root %s; test-artifact rule skipped for this dir\n' "$test_dir" "$resolved_root" >&2
          test_dir="" ;;
    esac
  fi
  planning_dir="${planning_dir#./}"
  test_dir="${test_dir#./}"
  [ -n "$planning_dir" ] || planning_dir="$_IC_PLANNING_DEFAULT"
  [ -n "$test_dir" ] || test_dir="$_IC_TEST_DEFAULT"

  printf '%s\t%s' "$planning_dir" "$test_dir"
}

# _ic_realpath_owner <realpath_map> <keys_file> <resolved_path>
#   Print the story key that owns <resolved_path> on the side defined by
#   <keys_file>. Filters the realpath_map to entries whose owner ($3) is
#   present in <keys_file>, then prints the first match for the given path.
#   Defensive backup: the direct-overlap check catches every realistic case
#   first; this branch is currently unreachable (see Phase 3 invariant).
_ic_realpath_owner() {
  local rmap="$1" kf="$2" rpath="$3"
  awk -F'\t' -v p="$rpath" '
    FILENAME == ARGV[1] { w[$1]=1; next }
    $2==p && ($3 in w) { print $3; exit }
  ' "$kf" "$rmap"
}

# _ic_path_owner <keys_file> <resolved_dir> <path>
#   Print the first story key of <keys_file> whose resolved paths hold <path>.
_ic_path_owner() {
  _IC_RD="$2" _IC_P="$3" awk '
    {
      f = ENVIRON["_IC_RD"] "/" $0 ".txt"
      while ((getline line < f) > 0) if ((line "") == (ENVIRON["_IC_P"] "")) { print; exit }
      close(f)
    }
  ' "$1"
}

# _ic_shared_family <cand_keys> <act_keys> <type_dir> <resolved_dir> <section_dir> <planning_dir> <test_dir>
#   Compare the planning-artifact families that two sprints touch, in one
#   awk for all stories. Prints nothing, or for the first shared family:
#     family<TAB><name>      both touch this family
#     section<TAB><name>     both touch this section of the config file
#     config<TAB>file        both touch the config file, one without sections
#   A directory literal (trailing /) that is a parent of a family anchor
#   belongs to EVERY family beneath it.
_ic_shared_family() {
  _IC_TD="$3" _IC_RD="$4" _IC_SD="$5" _IC_PD="$6" _IC_XD="$7" _IC_CFG="$_IC_CONFIG_REL" awk '
    function anchor(fam, path, folder) { an++; afam[an] = fam; apath[an] = path; afolder[an] = folder }
    function add(fam, key) {
      has[side, fam] = 1
      if (fam == "config" && !((side, key) in seen)) { seen[side, key] = 1; cfg[side, ++ncfg[side]] = key }
    }
    function classify(path, key,    i, dir) {
      if (path == "") return
      if (path == config) { add("config", key); return }
      dir = (path ~ /\/$/)
      for (i = 1; i <= an; i++) {
        if (path == apath[i] || (afolder[i] && index(path, apath[i]) == 1) || (dir && index(apath[i], path) == 1))
          add(afam[i], key)
      }
    }
    # Sort the config stories of one side by key.
    function sort_cfg(s,    i, j, v) {
      for (i = 2; i <= ncfg[s]; i++) {
        v = cfg[s, i]
        for (j = i - 1; j >= 1 && (cfg[s, j] "") > (v ""); j--) cfg[s, j + 1] = cfg[s, j]
        cfg[s, j + 1] = v
      }
    }
    function load_sections(key,    f, line) {
      if (key in nsec) return
      nsec[key] = 0; f = ENVIRON["_IC_SD"] "/" key ".txt"
      while ((getline line < f) > 0) sec[key, ++nsec[key]] = line
      close(f)
    }
    # Compare two stories that both touch the config file. Prints a result
    # and returns 1 when they share a section or one of them names none.
    function config_pair(x, y,    i, v, n, best, found) {
      load_sections(x); load_sections(y)
      if (!nsec[x] || !nsec[y]) { print "config\tfile"; return 1 }
      split("", n)
      for (i = 1; i <= nsec[x]; i++) n[sec[x, i]]++
      for (i = 1; i <= nsec[y]; i++) n[sec[y, i]]++
      for (v in n) if (n[v] > 1 && (!found || (v "") < (best ""))) { best = v; found = 1 }
      if (found) print "section\t" best
      return found
    }
    BEGIN {
      pd = ENVIRON["_IC_PD"]; td = ENVIRON["_IC_XD"]; config = ENVIRON["_IC_CFG"]
      anchor("architecture", pd "/architecture/", 1)
      anchor("prd", pd "/prd/", 1)
      anchor("epics", pd "/epics-and-stories.md", 0); anchor("epics", pd "/epics/", 1)
      anchor("test-plan", pd "/test-plan.md", 0); anchor("test-plan", td "/test-plan.md", 0)
      anchor("test-plan", td "/strategy/test-plan.md", 0)
      anchor("threat-model", pd "/threat-model.md", 0)
      anchor("traceability", pd "/traceability-matrix.md", 0); anchor("traceability", td "/traceability-matrix.md", 0)
      anchor("traceability", td "/strategy/traceability-matrix.md", 0)
      anchor("config", config, 0)
    }
    $0 != "" {
      key = $0; f = ENVIRON["_IC_TD"] "/" key "_type.txt"
      while ((getline line < f) > 0) { sub(/\t.*/, "", line); classify(line, key) }
      close(f)
      f = ENVIRON["_IC_RD"] "/" key ".txt"
      while ((getline line < f) > 0) classify(line, key)
      close(f)
    }
    END {
      nf = split("architecture config epics prd test-plan threat-model traceability", fams, " ")
      for (i = 1; i <= nf; i++) {
        fam = fams[i]
        if (!((1, fam) in has) || !((2, fam) in has)) continue
        if (fam != "config") { print "family\t" fam; exit }
        sort_cfg(1); sort_cfg(2)
        for (a = 1; a <= ncfg[1]; a++) for (b = 1; b <= ncfg[2]; b++)
          if (config_pair(cfg[1, a], cfg[2, b])) exit
      }
    }
  ' side=1 "$1" side=2 "$2"
}

# _ic_run_rules_cd <candidate_id> <active_csv> <membership_file> <resolved_file> <tmpdir>
#   Evaluate rules (c) and (d) for the candidate against all active sprints.
#   Writes PASS/FAIL lines to stdout. FAIL lines also to stderr.
#   Returns 0 if all pass, 1 if any fail.
_ic_run_rules_cd() {
  local candidate="$1" active_csv="$2" membership_f="$3" resolved_f="$4" tmpdir="$5"

  local ts_dir="$tmpdir/touchsets"
  local cs_dir="$tmpdir/configsections"
  mkdir -p "$ts_dir" "$cs_dir"

  # Resolve artifact directories for family classification.
  # Fail closed: if resolution fails, propagate the error so the check
  # exits non-zero rather than silently skipping rule (d).
  local art_dirs pdir tdir
  art_dirs="$(_ic_resolve_artifact_dirs)" || {
    printf 'FAIL indeterminate: artifact-dir resolution failed\n'
    printf 'FAIL indeterminate: artifact-dir resolution failed\n' >&2
    return 1
  }
  pdir="${art_dirs%%	*}"
  tdir="${art_dirs#*	}"

  # ---- Phase 1: Collect and validate touch-sets for all stories ----
  # Batch approach: single awk invocation parses ALL story files at once.
  # Input: membership file (key<TAB>sprint) and resolved file (key<TAB>path).
  # Output: consolidated TSV files for downstream phases.
  local all_globs_file="$tmpdir/all_globs.txt"
  : > "$all_globs_file"
  : > "$tmpdir/ts_meta.tsv"
  : > "$cs_dir/_has_field.txt"

  # Build list of story files to parse (key<TAB>sprint<TAB>file).
  local parse_input="$tmpdir/parse_input.tsv"
  awk -F'\t' '
    FILENAME == ARGV[1] { sprint[$1] = $2; next }
    { if ($1 in sprint) printf "%s\t%s\t%s\n", $1, sprint[$1], $2 }
  ' "$membership_f" "$resolved_f" > "$parse_input" || _ic_die "story list failed"

  # Check all keys have resolved files.
  local missing_key
  missing_key="$(awk -F'\t' '
    FILENAME == ARGV[1] { has[$1] = 1; next }
    !($1 in has) { print $1; exit }
  ' "$resolved_f" "$membership_f")"
  if [ -n "$missing_key" ]; then
    _ic_die "missing file: $missing_key"
  fi

  # ---- Cache layer ----
  # When GAIA_IC_CACHE_DIR is set, cache parsed touch-set data per story
  # file. Format: line 1 = "V2 <data_line_count> <cksum of lines 2..N>",
  # line 2 = cksum of the story file, lines 3..N = data, last data line =
  # META. Validated on read; a damaged or old-format entry is re-read.
  # All md5 and cksum calls are batched.
  local all_parsed="$tmpdir/all_parsed.tsv"
  : > "$all_parsed"
  local pr_prefix="${_IC_PROJECT_ROOT%/}/"
  local _ic_cache_dir="${GAIA_IC_CACHE_DIR:-}"
  local parse_needed="$parse_input"  # default: parse all

  if [ -n "$_ic_cache_dir" ] && [ -d "$_ic_cache_dir" ]; then
    local cached_parsed="$tmpdir/cached_parsed.tsv"
    local uncached_input="$tmpdir/uncached_input.tsv"
    : > "$cached_parsed"
    : > "$uncached_input"

    # Batch md5: write each path to a numbered file, one md5 call.
    local _md5_dir="$tmpdir/md5_in"
    mkdir -p "$_md5_dir"
    local _pi=0
    while IFS=$'\t' read -r _ck _cs _cf; do
      [ -n "$_ck" ] || continue
      _pi=$((_pi + 1))
      # Zero-pad so glob order matches input order.
      printf -v _padded '%06d' "$_pi"
      printf '%s' "$_cf" > "$_md5_dir/$_padded"
    done < "$parse_input"

    local _md5_map="$tmpdir/md5_map.tsv"
    : > "$_md5_map"
    if [ "$_pi" -gt 0 ]; then
      local _md5_out
      if command -v md5 >/dev/null 2>&1; then
        _md5_out="$(cd "$_md5_dir" && md5 -q ./* 2>/dev/null)" || _md5_out=""
      else
        _md5_out="$(cd "$_md5_dir" && md5sum ./* 2>/dev/null)" || _md5_out=""
      fi
      if [ -n "$_md5_out" ]; then
        local _md5_lines _expected_lines="$_pi"
        _md5_lines="$(printf '%s\n' "$_md5_out" | wc -l | tr -d ' ')"
        if [ "$_md5_lines" -eq "$_expected_lines" ]; then
          # Single awk joins parse_input with md5 output by position.
          local _md5_raw="$tmpdir/md5_raw.txt"
          printf '%s\n' "$_md5_out" > "$_md5_raw"
          if command -v md5 >/dev/null 2>&1; then
            awk -F'\t' 'FILENAME == ARGV[1] { hash[NR]=$0; next } { printf "%s\t%s\n", $0, hash[FNR] }' \
              "$_md5_raw" "$parse_input" > "$_md5_map" 2>/dev/null || : > "$_md5_map"
          else
            awk 'FILENAME == ARGV[1] { split($0,a," "); hash[NR]=a[1]; next } { printf "%s\t%s\n", $0, hash[FNR] }' \
              "$_md5_raw" "$parse_input" > "$_md5_map" 2>/dev/null || : > "$_md5_map"
          fi
        fi
      fi
    fi
    rm -rf "$_md5_dir"

    # If md5 batch failed, skip cache for this run (read all stories).
    if [ ! -s "$_md5_map" ] && [ "$_pi" -gt 0 ]; then
      cp "$parse_input" "$uncached_input"
    else
      # Batch cksum (before-read): all story files, NUL-separated.
      local _cksum_before="$tmpdir/cksum_before.tsv"
      : > "$_cksum_before"
      if [ -s "$_md5_map" ]; then
        local _ck_out
        _ck_out="$(awk -F'\t' '{ print $3 }' "$_md5_map" | tr '\n' '\0' | xargs -0 cksum 2>/dev/null)" || _ck_out=""
        if [ -n "$_ck_out" ]; then
          printf '%s\n' "$_ck_out" | awk '{ fn=$0; sub(/^[0-9]+ [0-9]+ /, "", fn); ck=$1 " " $2; print fn "\t" ck }' > "$_cksum_before" 2>/dev/null || : > "$_cksum_before"
        fi
      fi

      # Read all existing cache entries in one awk: validate format.
      if [ -s "$_md5_map" ]; then
        # Remove symlinks in place of entries for this run (shell [ -L ]).
        while IFS=$'\t' read -r _ck _cs _cf _ch; do
          [ -n "$_ch" ] || continue
          local _ce="${_ic_cache_dir}/${_ch}"
          if [ -L "$_ce" ]; then rm -f "$_ce" 2>/dev/null || true; fi
        done < "$_md5_map"

        local _cr_rc=0
        local _body_dir="$tmpdir/cache_body" _body_ck="$tmpdir/cache_body_ck.txt"
        local _cache_cand="$tmpdir/cache_cand.tsv"
        mkdir -p "$_body_dir"
        : > "$_cache_cand"
        : > "$_body_ck"
        # Step 1: entries of the right form and for the present story file.
        # Lines 2..N of each go to a numbered file for the checksum.
        awk -F'\t' -v cdir="$_ic_cache_dir" -v ckbf="$_cksum_before" -v bdir="$_body_dir" -v cand="$_cache_cand" -v uout="$uncached_input" '
          BEGIN {
            while ((getline line < ckbf) > 0) {
              p = line; sub(/\t.*/, "", p); ck = line; sub(/[^\t]*\t/, "", ck)
              ckmap[p] = ck
            }
            close(ckbf)
          }
          {
            key = $1; path = $3; cf = cdir "/" $4
            nlines = 0; split("", lines)
            while ((getline cline < cf) > 0) lines[++nlines] = cline
            close(cf)
            ok = (nlines >= 3 && lines[1] ~ /^V2 [0-9]+ [0-9]+ [0-9]+$/)
            if (ok) { split(lines[1], head, " "); ok = (nlines == 2 + head[2]) }
            if (ok) ok = ((path in ckmap) && (ckmap[path] "") == (lines[2] ""))
            for (i = 3; ok && i <= nlines; i++) {
              split(lines[i], col, "\t")
              if ((col[1] "") != (key "") || (col[2] == "META") != (i == nlines)) ok = 0
            }
            if (!ok) { print $1 "\t" $2 "\t" $3 >> uout; next }
            name = sprintf("%06d", NR); bf = bdir "/" name
            for (i = 2; i <= nlines; i++) print lines[i] > bf
            close(bf)
            print name "\t" head[3] " " head[4] "\t" $1 "\t" $2 "\t" $3 >> cand
          }
        ' "$_md5_map" 2>/dev/null || _cr_rc=$?
        # Step 2: one checksum call; keep the entries whose lines match.
        if [ "$_cr_rc" -eq 0 ] && [ -s "$_cache_cand" ]; then
          (cd "$_body_dir" && cksum ./*) > "$_body_ck" 2>/dev/null || : > "$_body_ck"
          awk -F'\t' -v bck="$_body_ck" -v bdir="$_body_dir" -v cout="$cached_parsed" -v uout="$uncached_input" '
            BEGIN {
              while ((getline line < bck) > 0) { split(line, c, " "); sub(/^\.\//, "", c[3]); sum[c[3]] = c[1] " " c[2] }
              close(bck)
            }
            {
              if ((sum[$1] "") != ($2 "")) { print $3 "\t" $4 "\t" $5 >> uout; next }
              bf = bdir "/" $1; n = 0
              while ((getline line < bf) > 0) if (++n > 1) print line >> cout
              close(bf)
            }
          ' "$_cache_cand" 2>/dev/null || _cr_rc=$?
        fi
        rm -rf "$_body_dir"
        if [ "$_cr_rc" -ne 0 ]; then
          # Cache reader crashed: discard partial results, read all stories.
          : > "$cached_parsed"
          cp "$parse_input" "$uncached_input"
        fi
      fi
    fi
    parse_needed="$uncached_input"
  fi

  # Batch parse story files that need parsing (all, or only uncached).
  local fresh_parsed="$tmpdir/fresh_parsed.tsv"
  : > "$fresh_parsed"

  if [ -s "$parse_needed" ]; then
  awk -F'\t' -v parse_input_f="$parse_needed" '
    BEGIN {
      while ((getline line < parse_input_f) > 0) {
        n = split(line, parts, "\t")
        if (n >= 3) { nfiles++; file_key[nfiles] = parts[1]; file_path[nfiles] = parts[3] }
      }
      close(parse_input_f)
      for (fi = 1; fi <= nfiles; fi++) {
        cur_key = file_key[fi]; fp = file_path[fi]
        in_fm = 0; started = 0; f = 0; has_ts = 0; has_cs = 0
        while ((getline fline < fp) > 0) {
          if (fline ~ /^---[[:space:]]*$/) {
            if (!started) { started = 1; in_fm = 1; continue }
            else { in_fm = 0; continue }
          }
          if (!in_fm) continue
          if (fline ~ /^predicted_touch_set:/) {
            has_ts = 1; f = 1
            sub(/^predicted_touch_set:[[:space:]]*/, "", fline)
            if (match(fline, /^\[/)) {
              sub(/^\[/, "", fline); sub(/\][[:space:]]*$/, "", fline)
              nn = split(fline, items, /[[:space:]]*,[[:space:]]*/)
              for (ii = 1; ii <= nn; ii++) {
                v = items[ii]; gsub(/^["'"'"'"'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'"'"'"'[:space:]]+$/, "", v)
                if (v != "") printf "%s\tTS\t%s\n", cur_key, v
              }
            }
            continue
          }
          if (fline ~ /^predicted_config_sections:/) {
            has_cs = 1; f = 2
            sub(/^predicted_config_sections:[[:space:]]*/, "", fline)
            if (match(fline, /^\[/)) {
              sub(/^\[/, "", fline); sub(/\][[:space:]]*$/, "", fline)
              nn = split(fline, items, /[[:space:]]*,[[:space:]]*/)
              for (ii = 1; ii <= nn; ii++) {
                v = items[ii]; gsub(/^["'"'"'"'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'"'"'"'[:space:]]+$/, "", v)
                if (v != "") printf "%s\tCS\t%s\n", cur_key, v
              }
            }
            continue
          }
          if (f > 0 && fline ~ /^[[:space:]]*-[[:space:]]/) {
            v = fline; sub(/^[[:space:]]*-[[:space:]]*/, "", v)
            gsub(/^["'"'"'"'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'"'"'"'[:space:]]+$/, "", v)
            if (v != "") printf "%s\t%s\t%s\n", cur_key, (f == 1 ? "TS" : "CS"), v
            continue
          }
          if (f > 0 && fline ~ /^[^[:space:]-]/) f = 0
        }
        close(fp)
        printf "%s\tMETA\t%d\t%d\n", cur_key, has_ts, has_cs
      }
    }
  ' /dev/null > "$fresh_parsed" || {
    printf 'FAIL indeterminate: touch-set parse failed\n'
    printf 'FAIL indeterminate: touch-set parse failed\n' >&2
    return 1
  }

  # Write cache entries to a staging directory, then move into place.
  if [ -n "$_ic_cache_dir" ] && [ -d "$_ic_cache_dir" ] && [ -s "$fresh_parsed" ]; then
    # Batch cksum (after-read): freshly-parsed story files, NUL-separated.
    local _cksum_after="$tmpdir/cksum_after.tsv"
    : > "$_cksum_after"
    if [ -s "$parse_needed" ]; then
      local _ck_out_w
      _ck_out_w="$(awk -F'\t' '{ print $3 }' "$parse_needed" | tr '\n' '\0' | xargs -0 cksum 2>/dev/null)" || _ck_out_w=""
      if [ -n "$_ck_out_w" ]; then
        printf '%s\n' "$_ck_out_w" | awk '{ fn=$0; sub(/^[0-9]+ [0-9]+ /, "", fn); ck=$1 " " $2; print fn "\t" ck }' > "$_cksum_after" 2>/dev/null || : > "$_cksum_after"
      fi
    fi

    local _cksum_before_file="$tmpdir/cksum_before.tsv"

    # Create staging directory inside the cache dir.
    local _stage=""
    _stage="$(mktemp -d "$_ic_cache_dir/.ic.XXXXXX" 2>/dev/null)" || _stage=""
    if [ -n "$_stage" ]; then
      _IC_CACHE_STAGE="$_stage"

      # Re-use the md5 map (no second build needed; without it, no entries).
      local _fresh_md5="$tmpdir/fresh_md5.tsv"
      : > "$_fresh_md5"
      if [ -s "$_md5_map" ]; then
        awk -F'\t' 'FILENAME == ARGV[1] { want[$1]=1; next } $1 in want' "$uncached_input" "$_md5_map" > "$_fresh_md5" 2>/dev/null || : > "$_fresh_md5"
      fi

      # Write entries: only when before-cksum == after-cksum.
      # META must be the last data line. An entry whose path is a
      # directory is never written (the mv would fail).
      if [ -s "$_fresh_md5" ]; then
        # Step 1: lines 2..N of each entry; the folder is outside the cache.
        local _wbody_dir="$tmpdir/stage_body" _wbody_ck="$tmpdir/stage_body_ck.txt"
        mkdir -p "$_wbody_dir"
        awk -F'\t' -v fresh="$fresh_parsed" -v ckbf="$_cksum_before_file" -v ckaf="$_cksum_after" -v bdir="$_wbody_dir" '
          BEGIN {
            while ((getline line < ckbf) > 0) { p=line; sub(/\t.*/,"",p); ck=line; sub(/[^\t]*\t/,"",ck); before[p]=ck }
            close(ckbf)
            while ((getline line < ckaf) > 0) { p=line; sub(/\t.*/,"",p); ck=line; sub(/[^\t]*\t/,"",ck); after[p]=ck }
            close(ckaf)
            while ((getline line < fresh) > 0) {
              split(line, col, "\t"); k = col[1]
              if (col[2] == "META") { meta[k] = line }
              else { data[k] = data[k] line "\n" }
            }
            close(fresh)
          }
          {
            key=$1; path=$3; bf = bdir "/" $4
            if (!(path in before) || !(path in after)) next
            if (before[path] != after[path]) next
            if (!(key in meta)) next
            printf "%s\n%s%s\n", before[path], data[key], meta[key] > bf
            close(bf)
          }
        ' "$_fresh_md5" 2>/dev/null || true
        # Step 2: one checksum call, then the entries with their first line.
        (cd "$_wbody_dir" && cksum ./*) > "$_wbody_ck" 2>/dev/null || : > "$_wbody_ck"
        awk -v bdir="$_wbody_dir" -v stage="$_stage" '
          {
            name = $3; sub(/^\.\//, "", name); bf = bdir "/" name; cf = stage "/" name
            n = 0; body = ""
            while ((getline line < bf) > 0) { n++; body = body line "\n" }
            close(bf)
            if (n < 2) next
            printf "V2 %d %s %s\n%s", n - 1, $1, $2, body > cf
            close(cf)
          }
        ' "$_wbody_ck" 2>/dev/null || true
        rm -rf "$_wbody_dir"
      fi

      # Move staged entries into place with one mv call.
      # Remove staged files whose target is a directory first.
      local _se
      for _se in "$_stage"/*; do
        [ -f "$_se" ] || continue
        local _sn="${_se##*/}"
        if [ -d "$_ic_cache_dir/$_sn" ]; then rm -f "$_se" 2>/dev/null || true; fi
      done
      # One mv for all remaining files.
      # shellcheck disable=SC2086
      if ls "$_stage"/* >/dev/null 2>&1; then
        mv -f "$_stage"/* "$_ic_cache_dir"/ 2>/dev/null || true
      fi
      rm -rf "$_stage" 2>/dev/null || true
      _IC_CACHE_STAGE=""
    fi
  fi

  fi  # end if [ -s "$parse_needed" ]

  # Merge cached + fresh parsed data in parse_input order (one awk).
  if [ -n "$_ic_cache_dir" ] && [ -d "$_ic_cache_dir" ]; then
    local _all_data="$tmpdir/_all_data.tsv"
    cat "$cached_parsed" "$fresh_parsed" > "$_all_data"
    awk -F'\t' '
      FILENAME == ARGV[1] { data[$1] = data[$1] $0 "\n"; next }
      { if ($1 in data) { printf "%s", data[$1]; delete data[$1] } }
    ' "$_all_data" "$parse_input" > "$all_parsed" 2>/dev/null || cp "$_all_data" "$all_parsed"
  else
    cp "$fresh_parsed" "$all_parsed"
  fi

  # Pre-validate all TS entries through the canonical denylist before the
  # processing awk. The inline awk denylist is a fast pre-filter; this pass
  # catches anything it misses (e.g. bare backslashes) and fails closed.
  local _ts_deny_fail=""
  while IFS=$'\t' read -r _dk _dt _dv; do
    [ "$_dt" = "TS" ] || continue
    # Call the canonical check only when the entry holds one of its signs.
    # shellcheck disable=SC1003
    case "$_dv" in
      *'\'*|*'`'*|*'$'*|*'('*|*')'*|*';'*|*'|'*|*'&'*|*'>'*|*'<'*|*'#'*)
        if ! touch_set_denylist_check "$_dv" 2>/dev/null; then
          local _dk_sf=""
          _dk_sf="$(awk -F'\t' -v k="$_dk" '$1==k { print $3; exit }' "$parse_input" 2>/dev/null || true)"
          _ts_deny_fail="FAIL indeterminate: denylist rejected: ${_dv} in ${_dk_sf:-$_dk}"
          break
        fi ;;
    esac
  done < "$all_parsed"
  if [ -n "$_ts_deny_fail" ]; then
    printf '%s\n' "$_ts_deny_fail"
    printf '%s\n' "$_ts_deny_fail" >&2
    return 1
  fi

  # Process ALL parsed data in a single awk pass: check field presence,
  # classify entries, write per-story type files, config section files,
  # and metadata. This replaces the per-story bash loop.
  local _fail_msg=""
  _fail_msg="$(awk -F'\t' \
    -v ts_dir="$ts_dir" \
    -v cs_dir="$cs_dir" \
    -v globs_file="$all_globs_file" \
    -v meta_file="$tmpdir/ts_meta.tsv" \
    -v pr_prefix="${_IC_PROJECT_ROOT%/}/" \
  '
    FILENAME == ARGV[1] {
      # parse_input: key<TAB>sprint<TAB>file
      sprint[$1] = $2
      sfile[$1] = $3
      order[++nkeys] = $1
      next
    }

    # all_parsed: key<TAB>type<TAB>value[<TAB>extra]
    $2 == "META" { meta_ts[$1] = $3; meta_cs[$1] = $4; next }
    $2 == "TS" { ts[$1] = (ts[$1] == "" ? $3 : ts[$1] "\n" $3); next }
    $2 == "CS" { cs[$1] = (cs[$1] == "" ? $3 : cs[$1] "\n" $3); next }

    END {
      for (ki = 1; ki <= nkeys; ki++) {
        key = order[ki]
        sid = sprint[key]
        sf = sfile[key]

        # Missing predicted_touch_set on any story fails closed.
        if (meta_ts[key] != 1) {
          printf "FAIL indeterminate: missing predicted_touch_set: %s %s", sid, sf
          exit 0
        }

        # Write config sections file.
        cs_file = cs_dir "/" key ".txt"
        if (meta_cs[key] == 1 && cs[key] != "") {
          print cs[key] > cs_file
          close(cs_file)
          print key >> (cs_dir "/_has_field.txt")
        } else {
          printf "" > cs_file
          close(cs_file)
        }

        # Process touch-set entries: classify as literal/glob.
        type_file = ts_dir "/" key "_type.txt"
        printf "" > type_file
        has_literal = 0; has_glob = 0
        if (ts[key] != "") {
          n = split(ts[key], entries, "\n")
          for (ei = 1; ei <= n; ei++) {
            entry = entries[ei]
            if (entry == "") continue

            # Denylist check (inline — the signs of the canonical sanitizer,
            # and the double quote: inside an entry it is mostly the rest of
            # a comment behind the value, which would match no file).
            if (index(entry, "`") > 0 || index(entry, "$") > 0 || \
                index(entry, "(") > 0 || index(entry, ")") > 0 || \
                index(entry, ";") > 0 || index(entry, "|") > 0 || \
                index(entry, "&") > 0 || index(entry, ">") > 0 || \
                index(entry, "<") > 0 || index(entry, "\"") > 0) {
              printf "FAIL indeterminate: denylist rejected: %s in %s", entry, sf
              exit 0
            }
            # Backslash check: allowed only before glob metacharacters.
            if (index(entry, "\\") > 0) {
              elen = length(entry)
              for (bi = 1; bi <= elen; bi++) {
                bch = substr(entry, bi, 1)
                if (bch == "\\") {
                  nch = (bi < elen) ? substr(entry, bi + 1, 1) : ""
                  if (nch != "*" && nch != "?" && nch != "[" && nch != "]") {
                    printf "FAIL indeterminate: denylist rejected: %s in %s", entry, sf
                    exit 0
                  }
                  bi++
                }
              }
            }

            # Climb-out check.
            if (index("/" entry "/", "/../") > 0) {
              printf "FAIL indeterminate: climb-out rejected: %s in %s", entry, sf
              exit 0
            }

            # Absolute-to-relative normalization.
            if (substr(entry, 1, 1) == "/") {
              plen = length(pr_prefix)
              if (substr(entry, 1, plen) == pr_prefix) {
                entry = substr(entry, plen + 1)
              } else {
                printf "FAIL indeterminate: path outside project root: %s in %s", entry, sf
                exit 0
              }
            }

            # Classify: check for unescaped glob metacharacters.
            is_lit = 1
            elen = length(entry)
            for (ci = 1; ci <= elen; ci++) {
              ch = substr(entry, ci, 1)
              if (ch == "\\") { ci++; continue }
              if (ch == "*" || ch == "?" || ch == "[") { is_lit = 0; break }
            }

            if (is_lit) {
              # Un-escape backslash-escaped metacharacters.
              unesc = ""
              for (ci = 1; ci <= elen; ci++) {
                ch = substr(entry, ci, 1)
                if (ch == "\\" && ci < elen) {
                  nch = substr(entry, ci+1, 1)
                  if (nch == "*" || nch == "?" || nch == "[" || nch == "]") {
                    unesc = unesc nch
                    ci++
                    continue
                  }
                }
                unesc = unesc ch
              }
              printf "%s\tL\n", unesc >> type_file
              has_literal = 1
            } else {
              printf "%s\tG\n", entry >> type_file
              print entry >> globs_file
              has_glob = 1
            }
          }
        }
        close(type_file)

        # Metadata.
        printf "%s\t%s\t%d\t%d\n", key, sid, has_literal, has_glob >> meta_file
      }
      close(globs_file)
      close(meta_file)
      close(cs_dir "/_has_field.txt")
    }
  ' "$parse_input" "$all_parsed" 2>/dev/null)"
  local _awk_rc=$?

  if [ "$_awk_rc" -ne 0 ] && [ -z "$_fail_msg" ]; then
    _ic_die "touch-set classification failed (awk exit $_awk_rc)"
  fi

  if [ -n "$_fail_msg" ]; then
    printf '%s\n' "$_fail_msg"
    printf '%s\n' "$_fail_msg" >&2
    return 1
  fi

  # ---- Phase 2: Glob expansion (single find traversal with timeout) ----
  local expanded_file="$tmpdir/expanded_paths.txt"
  : > "$expanded_file"

  if [ -s "$all_globs_file" ]; then
    local exp_rc=0
    _expand_globs "$all_globs_file" "$_IC_PROJECT_ROOT" "$expanded_file" || exp_rc=$?
    if [ "$exp_rc" -eq 124 ] || [ "$exp_rc" -eq 137 ]; then
      local diag="FAIL indeterminate: expansion timed out"
      printf '%s\n' "$diag"
      printf '%s\n' "$diag" >&2
      return 1
    elif [ "$exp_rc" -ne 0 ]; then
      _ic_die "expansion failed (exit $exp_rc)"
    fi
  fi

  # ---- Phase 3: Build per-story resolved path sets ----
  # Batched: single realpath call for all literal paths, awk for classification.
  local resolved_dir="$tmpdir/resolved_paths"
  mkdir -p "$resolved_dir"
  local realpath_map="$tmpdir/realpath_map.tsv"
  : > "$realpath_map"
  : > "$tmpdir/glob_match.tsv"
  local cd_warnings=""

  # Resolve PROJECT_ROOT realpath once.
  local _ic_rpr
  _ic_rpr="$(realpath "${_IC_PROJECT_ROOT}" 2>/dev/null)" || _ic_rpr="${_IC_PROJECT_ROOT}"

  # Collect all literal paths from all stories in a single awk pass.
  # Without any story there is no type file to read.
  local all_literals="$tmpdir/all_literals.tsv"
  : > "$all_literals"
  [ ! -s "$tmpdir/ts_meta.tsv" ] || awk -F'\t' '
    FILENAME == ARGV[1] { sid[$1] = $2; next }
    {
      # Reading type files. Get the story key from the filename.
      fname = FILENAME
      sub(/.*\//, "", fname)     # strip directory
      sub(/_type\.txt$/, "", fname) # strip suffix
      if ($2 == "L") printf "%s\t%s\t%s\n", $1, fname, sid[fname]
    }
  ' "$tmpdir/ts_meta.tsv" "$ts_dir"/*_type.txt > "$all_literals" || _ic_die "path list failed"

  # Build list of existing files for batch realpath.
  local existing_files="$tmpdir/existing_files.txt"
  local _pr_noslash="${_IC_PROJECT_ROOT%/}"
  awk -F'\t' -v pr="$_pr_noslash" '
    {
      fp = pr "/" $1
      # Use getline to test file existence via system().
      # Faster: just emit all paths; realpath will fail on non-existing ones.
      print fp "\t" $1
    }
  ' "$all_literals" > "$tmpdir/all_fps.tsv"
  # Filter to existing files only (single test pass via shell test -e).
  : > "$existing_files"
  while IFS=$'\t' read -r fp norm; do
    [ -e "$fp" ] && printf '%s\t%s\n' "$fp" "$norm"
  done < "$tmpdir/all_fps.tsv" > "$existing_files"

  if [ -s "$existing_files" ]; then
    # Resolve all paths in one realpath call (NUL-separated).
    : > "$tmpdir/realpath_paired.tsv"
    local _rp_count _rp_out_lines
    _rp_count="$(wc -l < "$existing_files" | tr -d ' ')"
    local _rp_out=""
    _rp_out="$(awk -F'\t' '{ print $1 }' "$existing_files" | tr '\n' '\0' | xargs -0 realpath -- 2>/dev/null)" || _rp_out=""
    _rp_out_lines="$(printf '%s\n' "$_rp_out" | wc -l | tr -d ' ')"
    if [ -n "$_rp_out" ] && [ "$_rp_out_lines" -eq "$_rp_count" ]; then
      # Join by line number in one awk: existing_files and realpath output.
      local _rp_raw="$tmpdir/rp_raw.txt"
      printf '%s\n' "$_rp_out" > "$_rp_raw"
      local _rp_awk_rc=0
      awk -F'\t' 'FILENAME == ARGV[1] { rp[NR]=$0; next } { print $2 "\t" rp[FNR] }' \
        "$_rp_raw" "$existing_files" > "$tmpdir/realpath_paired.tsv" || _rp_awk_rc=$?
      if [ "$_rp_awk_rc" -ne 0 ]; then
        printf 'FAIL indeterminate: realpath join failed (awk exit %d)\n' "$_rp_awk_rc"
        printf 'FAIL indeterminate: realpath join failed (awk exit %d)\n' "$_rp_awk_rc" >&2
        return 1
      fi
    else
      # Fallback: per-path loop with its message.
      while IFS=$'\t' read -r fp norm; do
        [ -n "$fp" ] || continue
        local rp=""
        rp="$(realpath "$fp" 2>&1)" || {
          _ic_die "realpath failed for ${fp}: ${rp}"
        }
        printf '%s\t%s\n' "$norm" "$rp"
      done < "$existing_files" > "$tmpdir/realpath_paired.tsv"
    fi
  else
    : > "$tmpdir/realpath_paired.tsv"
  fi

  # Build resolved paths using awk on the paired data.
  # Also build per-sprint consolidated paths for Phase 4 (avoids per-story
  # cat loops later).
  local sprint_paths_dir="$tmpdir/sprint_paths"
  local sprint_types_dir="$tmpdir/sprint_types"
  mkdir -p "$sprint_paths_dir" "$sprint_types_dir"

  awk -F'\t' -v rpr="$_ic_rpr" -v rdir="$resolved_dir" -v rmapf="$realpath_map" \
              -v spdir="$sprint_paths_dir" '
    # Load realpath pairs: original<TAB>resolved
    FILENAME == ARGV[1] {
      rp[$1] = $2
      next
    }
    # all_literals: norm<TAB>skey<TAB>sid
    {
      norm = $1; skey = $2; sid = $3
      outf = rdir "/" skey ".txt"
      spf = spdir "/" sid ".txt"
      if (norm in rp) {
        resolved = rp[norm]
        if (index(resolved, rpr "/") == 1) {
          rel = substr(resolved, length(rpr) + 2)
          print rel >> outf
          print rel >> spf
          if (rel != norm) printf "%s\t%s\t%s\n", norm, rel, skey >> rmapf
        } else if (resolved == rpr) {
          print "." >> outf
          print "." >> spf
        } else {
          printf "WARN\t%s\t%s\t%s\n", norm, sid, skey >> (rdir "/_warnings.txt")
        }
      } else {
        print norm >> outf
        print norm >> spf
      }
    }
  ' "$tmpdir/realpath_paired.tsv" "$all_literals" || _ic_die "path list failed"

  # Build per-sprint type files by reading meta + type files in awk.
  awk -F'\t' -v tsdir="$ts_dir" -v stdir="$sprint_types_dir" '
    { sid[$1] = $2 }
    END {
      for (key in sid) {
        tf = tsdir "/" key "_type.txt"
        sf = stdir "/" sid[key] ".txt"
        while ((getline line < tf) > 0) print line >> sf
        close(tf)
      }
      # Close all output files.
      for (key in sid) close(stdir "/" sid[key] ".txt")
    }
  ' "$tmpdir/ts_meta.tsv" || _ic_die "path list failed"

  # Read any warnings.
  if [ -f "$resolved_dir/_warnings.txt" ]; then
    while IFS=$'\t' read -r wtype wnorm wsid wskey; do
      cd_warnings="${cd_warnings}WARN out-of-root path excluded: ${wnorm} (${wsid})
"
    done < "$resolved_dir/_warnings.txt"
    rm -f "$resolved_dir/_warnings.txt"
  fi

  # Handle glob entries: single awk pass matches all expanded paths against
  # all glob patterns. Converts find-path globs to awk regexes.
  # Output: per-story resolved paths and per-story glob-match status.
  if [ -s "$expanded_file" ] && [ -s "$all_globs_file" ]; then
    # Build a combined glob-to-story mapping from all type files.
    local glob_map="$tmpdir/glob_map.tsv"
    awk -F'\t' '
      FILENAME == ARGV[1] { sid[$1] = $2; next }
      {
        fname = FILENAME; sub(/.*\//, "", fname); sub(/_type\.txt$/, "", fname)
        if ($2 == "G" && fname in sid) printf "%s\t%s\t%s\n", $1, fname, sid[fname]
      }
    ' "$tmpdir/ts_meta.tsv" "$ts_dir"/*_type.txt > "$glob_map" || _ic_die "wildcard list failed"

    # Single awk pass: load globs, convert to regexes, match expanded paths.
    awk -F'\t' -v rdir="$resolved_dir" -v spdir="$sprint_paths_dir" \
               -v gmatch_f="$tmpdir/glob_match.tsv" '
      function glob_to_regex(g,    r, i, ch, len) {
        r = "^"
        len = length(g)
        for (i = 1; i <= len; i++) {
          ch = substr(g, i, 1)
          if (ch == "*") { r = r ".*" }
          else if (ch == "?") { r = r "." }
          else if (ch == "[") {
            # Pass character class through (find-path semantics).
            r = r "["
            i++
            while (i <= len) {
              ch = substr(g, i, 1)
              if (ch == "]") { r = r "]"; break }
              r = r ch
              i++
            }
          }
          else if (ch == ".") { r = r "\\." }
          else if (ch == "\\") { r = r "\\\\" }
          else if (ch == "^") { r = r "\\^" }
          else if (ch == "$") { r = r "\\$" }
          else if (ch == "+") { r = r "\\+" }
          else if (ch == "(") { r = r "\\(" }
          else if (ch == ")") { r = r "\\)" }
          else if (ch == "{") { r = r "\\{" }
          else if (ch == "}") { r = r "\\}" }
          else if (ch == "|") { r = r "\\|" }
          else { r = r ch }
        }
        r = r "$"
        return r
      }

      # Phase 1: load glob patterns and their story/sprint mappings.
      FILENAME == ARGV[1] {
        nglobs++
        glob_pattern[nglobs] = $1
        glob_regex[nglobs] = glob_to_regex($1)
        glob_story[nglobs] = $2
        glob_sprint[nglobs] = $3
        next
      }

      # Phase 2: for each expanded path, check against all glob regexes.
      {
        path = $0
        for (gi = 1; gi <= nglobs; gi++) {
          if (path ~ glob_regex[gi]) {
            key = glob_story[gi]
            sid = glob_sprint[gi]
            # Record match.
            print path >> (rdir "/" key ".txt")
            print path >> (spdir "/" sid ".txt")
            matched[gi] = 1
          }
        }
      }

      END {
        # Report which stories had glob matches.
        for (gi = 1; gi <= nglobs; gi++) {
          key = glob_story[gi]
          if (matched[gi]) {
            story_matched[key] = 1
            # Record matched glob patterns per sprint for shared-prefix eval.
            sid = glob_sprint[gi]
            print glob_pattern[gi] >> (rdir "/_matched_globs_" sid ".txt")
          }
        }
        # Write glob_match status.
        for (gi = 1; gi <= nglobs; gi++) {
          key = glob_story[gi]
          if (!(key in written)) {
            printf "%s\t%d\n", key, (story_matched[key] ? 1 : 0) >> gmatch_f
            written[key] = 1
          }
        }
        close(gmatch_f)
      }
    ' "$glob_map" "$expanded_file" || _ic_die "wildcard list failed"
  fi

  # Write glob_match=0 for stories without globs.
  local _zm_rc=0
  awk -F'\t' '$4 == 0 { printf "%s\t0\n", $1 }' "$tmpdir/ts_meta.tsv" >> "$tmpdir/glob_match.tsv" || _zm_rc=$?
  if [ "$_zm_rc" -ne 0 ]; then
    printf 'FAIL indeterminate: glob-match classification failed\n'
    printf 'FAIL indeterminate: glob-match classification failed\n' >&2
    return 1
  fi
  # Check for all-zero-match stories in one awk.
  # First occurrence of a key in glob_match decides (not last).
  local _zero_diag=""
  _zero_diag="$(awk -F'\t' '
    FILENAME==ARGV[1] { if (!($1 in gm)) gm[$1]=$2; next }
    FILENAME==ARGV[2] { rf[$1]=$2; next }
    { key=$1; sid=$2; has_lit=$3; has_glb=$4
      if (has_lit==0 && has_glb!=0 && (!(key in gm) || gm[key]==0)) {
        printf "FAIL indeterminate: all entries zero-match globs: %s %s", sid, rf[key]
        exit 0
      }
    }
  ' "$tmpdir/glob_match.tsv" "$resolved_f" "$tmpdir/ts_meta.tsv")"
  local _zm2_rc=$?
  if [ "$_zm2_rc" -ne 0 ]; then
    printf 'FAIL indeterminate: zero-match check failed\n'
    printf 'FAIL indeterminate: zero-match check failed\n' >&2
    return 1
  fi
  if [ -n "$_zero_diag" ]; then
    printf '%s\n' "$_zero_diag"
    printf '%s\n' "$_zero_diag" >&2
    return 1
  fi

  # Emit collected warnings (stdout only).
  if [ -n "$cd_warnings" ]; then
    printf '%s' "$cd_warnings"
  fi

  # ---- Phase 4: Per-active-sprint rules (c)/(d) evaluation ----
  # Pre-build per-sprint consolidated data in a single pass to minimize
  # subprocess spawns during the comparison loop.
  local _ic_config_path="$_IC_CONFIG_REL"

  # Use pre-built per-sprint files from Phase 3.
  # Pre-build candidate keys list once.
  local cand_keys_f="$tmpdir/cand_keys.txt"
  awk -F'\t' -v s="$candidate" '$2 == s { print $1 }' "$membership_f" > "$cand_keys_f"

  # Filter config path once for candidate sprint.
  local cand_paths_filtered="$tmpdir/cand_paths_f.txt"
  local cand_types_filtered="$tmpdir/cand_types_f.txt"
  local _cand_sp="$sprint_paths_dir/${candidate}.txt"
  local _cand_st="$sprint_types_dir/${candidate}.txt"
  [ -f "$_cand_sp" ] || : > "$_cand_sp"
  [ -f "$_cand_st" ] || : > "$_cand_st"
  /usr/bin/grep -Fxv -- "$_ic_config_path" "$_cand_sp" > "$cand_paths_filtered" 2>/dev/null || : > "$cand_paths_filtered"
  /usr/bin/grep -Fv -- "$_ic_config_path" "$_cand_st" > "$cand_types_filtered" 2>/dev/null || : > "$cand_types_filtered"

  local cd_overall_rc=0
  local active_id

  while IFS= read -r active_id; do
    [ -n "$active_id" ] || continue
    local rule_c_fail=0 rule_d_fail=0
    local rule_c_diag="" rule_d_diag=""

    # Use pre-built per-sprint files; filter config path.
    # R77: skip the carried-over key in this sprint's comparison.
    local act_keys_f="$tmpdir/act_keys_${active_id}.txt"
    local _skip_key="" _skip_sprint=""
    if [ -n "$_IC_SKIP_KEY_SPRINT" ]; then
      _skip_key="${_IC_SKIP_KEY_SPRINT%%:*}"
      _skip_sprint="${_IC_SKIP_KEY_SPRINT#*:}"
    fi
    if [ -n "$_skip_key" ] && [ "$_skip_sprint" = "$active_id" ]; then
      awk -F'\t' -v s="$active_id" -v sk="$_skip_key" \
        '$2 == s && $1 != sk { print $1 }' "$membership_f" > "$act_keys_f"
    else
      awk -F'\t' -v s="$active_id" '$2 == s { print $1 }' "$membership_f" > "$act_keys_f"
    fi

    local _act_sp="$sprint_paths_dir/${active_id}.txt"
    local _act_st="$sprint_types_dir/${active_id}.txt"
    [ -f "$_act_sp" ] || : > "$_act_sp"
    [ -f "$_act_st" ] || : > "$_act_st"

    local act_paths_filtered="$tmpdir/act_paths_f_${active_id}.txt"
    local act_types_filtered="$tmpdir/act_types_f_${active_id}.txt"
    /usr/bin/grep -Fxv -- "$_ic_config_path" "$_act_sp" > "$act_paths_filtered" 2>/dev/null || : > "$act_paths_filtered"
    /usr/bin/grep -Fv -- "$_ic_config_path" "$_act_st" > "$act_types_filtered" 2>/dev/null || : > "$act_types_filtered"

    local cand_all_paths="$cand_paths_filtered"
    local cand_all_types="$cand_types_filtered"
    local act_all_paths="$act_paths_filtered"
    local act_all_types="$act_types_filtered"

    # 1. Direct path overlap (resolved paths).
    # De-duplicate each side independently so intra-sprint duplicates
    # (two stories in one sprint sharing a path) cannot trigger uniq -d.
    local overlap_path=""
    overlap_path="$({ sort -u "$cand_all_paths"; sort -u "$act_all_paths"; } 2>/dev/null | sort | uniq -d | head -1)" || true
    if [ -n "$overlap_path" ]; then
      # Find which stories own this path.
      local ck_owner ak_owner
      ck_owner="$(_ic_path_owner "$cand_keys_f" "$resolved_dir" "$overlap_path")"
      ak_owner="$(_ic_path_owner "$act_keys_f" "$resolved_dir" "$overlap_path")"
      rule_c_fail=1
      rule_c_diag="FAIL rule (c): paths overlap ${ck_owner:-?} and ${ak_owner:-?}: ${overlap_path} (${candidate} -> ${active_id})"
    fi

    # 2. Realpath-based overlap (symlinks resolving to same path).
    if [ "$rule_c_fail" -eq 0 ] && [ -s "$realpath_map" ]; then
      local cand_reals="$tmpdir/cand_reals_${active_id}.txt"
      local act_reals="$tmpdir/act_reals_${active_id}.txt"
      awk -F'\t' -v cfg="$_ic_config_path" '
        FILENAME == ARGV[1] { want[$1] = 1; next }
        ($3 in want) && $2 != cfg { print $2 }
      ' "$cand_keys_f" "$realpath_map" | sort -u > "$cand_reals"
      awk -F'\t' -v cfg="$_ic_config_path" '
        FILENAME == ARGV[1] { want[$1] = 1; next }
        ($3 in want) && $2 != cfg { print $2 }
      ' "$act_keys_f" "$realpath_map" | sort -u > "$act_reals"
      local real_overlap
      real_overlap="$(sort "$cand_reals" "$act_reals" 2>/dev/null | uniq -d | head -1)" || true
      if [ -n "$real_overlap" ]; then
        # Defensive: filter owner by side (realpath branch is currently
        # unreachable via direct-overlap superset, but kept correct for safety).
        local ck_owner ak_owner
        ck_owner="$(_ic_realpath_owner "$realpath_map" "$cand_keys_f" "$real_overlap")"
        ak_owner="$(_ic_realpath_owner "$realpath_map" "$act_keys_f" "$real_overlap")"
        rule_c_fail=1
        rule_c_diag="FAIL rule (c): paths overlap ${ck_owner:-?} and ${ak_owner:-?}: ${real_overlap} (${candidate} -> ${active_id})"
      fi
    fi

    # 3. Directory-literal prefix containment and literal-vs-glob overlap.
    if [ "$rule_c_fail" -eq 0 ]; then
      # Folders of the candidate against all active entries first, then the
      # folders of the active sprint against all candidate entries.
      local _dir_hit
      _dir_hit="$(awk -F'\t' '
        FILENAME == ARGV[1] { c[++nc] = $1; ct[nc] = $2; next }
        { a[++na] = $1; at[na] = $2 }
        END {
          for (i = 1; i <= nc; i++) if (ct[i] == "L" && c[i] ~ /\/$/)
            for (j = 1; j <= na; j++) if (index(a[j], c[i]) == 1) { print c[i] "\t" a[j]; exit }
          for (i = 1; i <= na; i++) if (at[i] == "L" && a[i] ~ /\/$/)
            for (j = 1; j <= nc; j++) if (index(c[j], a[i]) == 1) { print a[i] "\t" c[j]; exit }
        }
      ' "$cand_all_types" "$act_all_types")" || _ic_die "folder comparison failed"
      if [ -n "$_dir_hit" ]; then
        rule_c_fail=1
        rule_c_diag="FAIL rule (c): paths overlap ? and ?: ${_dir_hit%%	*} contains ${_dir_hit#*	} (${candidate} -> ${active_id})"
      fi
    fi

    # 4. Literal vs glob pattern match.
    if [ "$rule_c_fail" -eq 0 ]; then
      local cand_lits_f="$tmpdir/cand_lits_${active_id}.txt"
      local act_globs_f="$tmpdir/act_globs_${active_id}.txt"
      local act_lits_f="$tmpdir/act_lits2_${active_id}.txt"
      local cand_globs_f="$tmpdir/cand_globs_${active_id}.txt"
      awk -F'\t' '$2=="L" { print $1 }' "$cand_all_types" > "$cand_lits_f" 2>/dev/null || true
      awk -F'\t' '$2=="G" { print $1 }' "$act_all_types" > "$act_globs_f" 2>/dev/null || true
      awk -F'\t' '$2=="L" { print $1 }' "$act_all_types" > "$act_lits_f" 2>/dev/null || true
      awk -F'\t' '$2=="G" { print $1 }' "$cand_all_types" > "$cand_globs_f" 2>/dev/null || true

      # Check candidate literals against active globs.
      if [ -s "$cand_lits_f" ] && [ -s "$act_globs_f" ]; then
        while IFS= read -r clit; do
          [ -n "$clit" ] || continue
          while IFS= read -r aglob; do
            [ -n "$aglob" ] || continue
            # shellcheck disable=SC2254
            case "$clit" in $aglob)
              rule_c_fail=1
              rule_c_diag="FAIL rule (c): paths overlap ? and ?: ${clit} matches ${aglob} (${candidate} -> ${active_id})"
              break 2 ;; esac
          done < "$act_globs_f"
        done < "$cand_lits_f"
      fi
      # Check active literals against candidate globs.
      if [ "$rule_c_fail" -eq 0 ] && [ -s "$act_lits_f" ] && [ -s "$cand_globs_f" ]; then
        while IFS= read -r alit; do
          [ -n "$alit" ] || continue
          while IFS= read -r cglob; do
            [ -n "$cglob" ] || continue
            # shellcheck disable=SC2254
            case "$alit" in $cglob)
              rule_c_fail=1
              rule_c_diag="FAIL rule (c): paths overlap ? and ?: ${alit} matches ${cglob} (${candidate} -> ${active_id})"
              break 2 ;; esac
          done < "$cand_globs_f"
        done < "$act_lits_f"
      fi
    fi

    # 5. Shared-prefix glob overlap (only between matched globs).
    # Uses pre-computed matched-glob files from Phase 3 awk.
    if [ "$rule_c_fail" -eq 0 ]; then
      local cand_matched_globs="$resolved_dir/_matched_globs_${candidate}.txt"
      local act_matched_globs="$resolved_dir/_matched_globs_${active_id}.txt"
      [ -f "$cand_matched_globs" ] || : > "$cand_matched_globs"
      [ -f "$act_matched_globs" ] || : > "$act_matched_globs"

      if [ -s "$cand_matched_globs" ] && [ -s "$act_matched_globs" ]; then
        while IFS= read -r cg; do
          [ -n "$cg" ] || continue
          local cp
          cp="$(_ic_glob_prefix "$cg")"
          [ -n "$cp" ] || continue
          while IFS= read -r ag; do
            [ -n "$ag" ] || continue
            local ap
            ap="$(_ic_glob_prefix "$ag")"
            [ -n "$ap" ] || continue
            case "$cp" in "${ap}"*) rule_c_fail=1; rule_c_diag="FAIL rule (c): shared prefix overlap ? and ?: ${cp} vs ${ap} (${candidate} -> ${active_id})"; break 2 ;; esac
            case "$ap" in "${cp}"*) rule_c_fail=1; rule_c_diag="FAIL rule (c): shared prefix overlap ? and ?: ${cp} vs ${ap} (${candidate} -> ${active_id})"; break 2 ;; esac
          done < "$act_matched_globs"
        done < "$cand_matched_globs"
      fi
    fi

    # ---- Rule (d): Planning-artifact family exclusivity ----
    local _family_hit
    _family_hit="$(_ic_shared_family "$cand_keys_f" "$act_keys_f" "$ts_dir" "$resolved_dir" "$cs_dir" "$pdir" "$tdir")" \
      || _ic_die "planning-artifact comparison failed"
    case "$_family_hit" in
      "") ;;
      "section	"*)
        rule_d_fail=1
        rule_d_diag="FAIL rule (d): config section \"${_family_hit#*	}\" (${candidate} -> ${active_id})" ;;
      "config	"*)
        rule_d_fail=1
        rule_d_diag="FAIL rule (d): config file \"${_IC_CONFIG_REL}\" (${candidate} -> ${active_id})" ;;
      *)
        rule_d_fail=1
        rule_d_diag="FAIL rule (d): planning-artifact conflict on ${_family_hit#*	} (${candidate} -> ${active_id})" ;;
    esac

    # ---- Emit results ----
    if [ "$rule_c_fail" -ne 0 ]; then
      printf '%s\n' "$rule_c_diag"
      printf '%s\n' "$rule_c_diag" >&2
      cd_overall_rc=1
    fi
    if [ "$rule_d_fail" -ne 0 ]; then
      printf '%s\n' "$rule_d_diag"
      printf '%s\n' "$rule_d_diag" >&2
      cd_overall_rc=1
    fi
    if [ "$rule_c_fail" -eq 0 ] && [ "$rule_d_fail" -eq 0 ]; then
      printf 'PASS rules (c),(d): %s vs %s\n' "$candidate" "$active_id"
    fi

  done <<< "$(printf '%s' "$active_csv" | tr ',' '\n')"

  return "$cd_overall_rc"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
  _ic_parse_args "$@"

  # Read config once; both readers use the stored text and exit code.
  local _resolve_config="${_IC_SCRIPT_DIR}/resolve-config.sh"
  if [ -x "$_resolve_config" ]; then
    _IC_CONFIG_RC=0
    _IC_CONFIG_TEXT="$(PROJECT_ROOT="$_IC_PROJECT_ROOT" \
      CLAUDE_PROJECT_ROOT="$_IC_PROJECT_ROOT" \
      "$_resolve_config" --all 2>/dev/null)" || _IC_CONFIG_RC=$?
  else
    _ic_die "config resolver not found or not executable"
  fi

  # Resolve planning paths.
  local planning_paths epics_file shards_dir
  planning_paths="$(_ic_resolve_planning_paths)"
  epics_file="${planning_paths%%	*}"
  shards_dir="${planning_paths#*	}"

  # ------------------------------------------------------------------
  # Carry-over mode: --candidate-stories overrides the candidate's keys.
  # ------------------------------------------------------------------
  local _ic_carryover_mode=0
  local candidate_state_file candidate_keys
  if [ -n "$_IC_CANDIDATE_STORIES" ]; then
    _ic_carryover_mode=1
    # In carry-over mode the candidate keys are the provided story keys,
    # not the stories listed in the candidate sprint's state file.
    candidate_keys="$(printf '%s' "$_IC_CANDIDATE_STORIES" | tr ',' '\n')"
    # Still resolve the candidate state file (the target sprint) because
    # the target's existing stories form part of the comparison context.
    candidate_state_file="$(_ic_resolve_state_file "$_IC_CANDIDATE" 2>/dev/null)" || true
  else
    candidate_state_file="$(_ic_resolve_state_file "$_IC_CANDIDATE")"
    candidate_keys="$(_ic_read_sprint_keys "$candidate_state_file")"
  fi

  # Resolve active sprints.
  local active_csv="$_IC_ACTIVE_LIST"
  if [ -z "$active_csv" ]; then
    active_csv="$(_ic_discover_active_sprints)"
  fi

  # In carry-over mode, the comparison set is every active sprint OTHER
  # THAN the source, INCLUDING the candidate/target (whose existing stories
  # may conflict with the carry-over keys). The discovery function already
  # excluded the candidate, so re-add it here.
  if [ "$_ic_carryover_mode" -eq 1 ]; then
    # Re-add the candidate/target sprint to the active set (discovery
    # excluded it because in activation mode it shouldn't compare against
    # itself; carry-over mode is different).
    local _state_dir="${_IC_PROJECT_ROOT:+${_IC_PROJECT_ROOT%/}/}.gaia/state"
    local _cand_file="${_state_dir}/sprint-status-${_IC_CANDIDATE}.yaml"
    if [ -f "$_cand_file" ]; then
      local _cand_st=""
      _cand_st="$(awk '/^status:/ { v=$0; sub(/^status:[[:space:]]*/, "", v); gsub(/["'"'"'[:space:]]/, "", v); print v; exit }' "$_cand_file" 2>/dev/null)" || true
      if [ "$_cand_st" = "active" ]; then
        if [ -n "$active_csv" ]; then
          active_csv="${active_csv},${_IC_CANDIDATE}"
        else
          active_csv="${_IC_CANDIDATE}"
        fi
      fi
    fi

    # Now exclude the source sprint.
    if [ -n "$_IC_FROM_SPRINT" ]; then
      local _filtered="" _aid
      while IFS= read -r _aid; do
        [ -n "$_aid" ] || continue
        if [ "$_aid" = "$_IC_FROM_SPRINT" ]; then
          continue  # Exclude source sprint
        fi
        _filtered="${_filtered}${_filtered:+,}${_aid}"
      done <<< "$(printf '%s' "$active_csv" | tr ',' '\n')"
      active_csv="$_filtered"
    fi
  fi

  # No active sprints — candidate passes trivially.
  if [ -z "$active_csv" ]; then
    if [ "$_ic_carryover_mode" -eq 1 ]; then
      local _ck
      while IFS= read -r _ck; do
        [ -n "$_ck" ] || continue
        printf 'PASS carry-over: %s (no active sprints to compare)\n' "$_ck"
      done <<< "$candidate_keys"
    fi
    exit 0
  fi

  local active_ids
  active_ids="$(printf '%s' "$active_csv" | tr ',' '\n')"

  # -------------------------------------------------------------------
  # Temp directory for consolidated data.
  # -------------------------------------------------------------------
  _IC_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/ic-check.XXXXXX")"
  local tmpdir="$_IC_TMPDIR"

  # Consolidated data files (TSV):
  #   membership.tsv:  KEY<TAB>SPRINT_ID
  #   adj.tsv:         FROM<TAB>TO          (direction-agnostic)
  #   directed.tsv:    FROM<TAB>TO          (depends_on direction)
  #   epics.tsv:       KEY<TAB>EPIC
  local membership="$tmpdir/membership.tsv"
  local adj_f="$tmpdir/adj.tsv"
  local directed_f="$tmpdir/directed.tsv"
  local epics_f="$tmpdir/epics.tsv"

  : > "$membership"
  : > "$adj_f"
  : > "$directed_f"
  : > "$epics_f"

  # -------------------------------------------------------------------
  # Register candidate stories.
  # -------------------------------------------------------------------
  # In carry-over mode, use a synthetic candidate id so the graph analysis
  # compares the carry-over keys against every active sprint (including the
  # target) without self-comparison issues. Save the real candidate for output.
  local _ic_real_candidate="$_IC_CANDIDATE"
  if [ "$_ic_carryover_mode" -eq 1 ]; then
    _IC_CANDIDATE="_carryover_${_ic_real_candidate}"
  fi

  local ckey
  while IFS= read -r ckey; do
    [ -n "$ckey" ] || continue
    printf '%s\t%s\n' "$ckey" "$_IC_CANDIDATE" >> "$membership"
  done <<< "$candidate_keys"

  # -------------------------------------------------------------------
  # Register active sprint stories.
  # In carry-over mode, exclude carry-over candidate keys from the
  # target sprint's membership so a re-run (where the key is already
  # in the target from a previous Phase B) does not compare the key
  # against its own copy and fail rule (b)/(c).
  # -------------------------------------------------------------------
  local aid
  while IFS= read -r aid; do
    [ -n "$aid" ] || continue
    local active_state_file active_keys akey
    active_state_file="$(_ic_sibling_state_file "$candidate_state_file" "$_ic_real_candidate" "$aid")" \
      || active_state_file="$(_ic_resolve_state_file "$aid")"
    active_keys="$(_ic_read_sprint_keys "$active_state_file")"
    while IFS= read -r akey; do
      [ -n "$akey" ] || continue
      # In carry-over mode, skip carry-over candidates in the target
      # sprint so a completed or partial rollover can be re-run.
      if [ "$_ic_carryover_mode" -eq 1 ] && [ "$aid" = "$_ic_real_candidate" ]; then
        local _skip_key=0 _ck2
        while IFS= read -r _ck2; do
          [ -n "$_ck2" ] || continue
          if [ "$_ck2" = "$akey" ]; then _skip_key=1; break; fi
        done <<< "$candidate_keys"
        [ "$_skip_key" -eq 1 ] && continue
      fi
      printf '%s\t%s\n' "$akey" "$aid" >> "$membership"
    done <<< "$active_keys"
  done <<< "$active_ids"

  # -------------------------------------------------------------------
  # Batch-resolve all story file paths (single find pass).
  # -------------------------------------------------------------------
  local all_keys_file="$tmpdir/all_keys.txt"
  awk -F'\t' '{ print $1 }' "$membership" | sort -u > "$all_keys_file"

  local resolved_f="$tmpdir/resolved.tsv"
  : > "$tmpdir/ext_refs.txt"
  _ic_batch_resolve_story_files "$all_keys_file" "$resolved_f"

  # -------------------------------------------------------------------
  # Apply overlays: each overlay replaces the on-disk story with the
  # same key, or adds a new story to the candidate sprint.
  # -------------------------------------------------------------------
  if [ -n "$_IC_OVERLAY_FILES" ]; then
    local _ov_file _ov_key
    while IFS= read -r _ov_file; do
      [ -n "$_ov_file" ] || continue
      [ -f "$_ov_file" ] || _ic_die "overlay file not found: $_ov_file"
      # Read key from overlay frontmatter.
      _ov_key="$(awk '
        BEGIN { in_fm=0; started=0 }
        /^---[[:space:]]*$/ {
          if (!started) { started=1; in_fm=1; next }
          else exit
        }
        !in_fm { next }
        /^key:[[:space:]]*/ {
          v = $0; sub(/^key:[[:space:]]*/, "", v)
          gsub(/^["'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'[:space:]]+$/, "", v)
          print v; exit
        }
      ' "$_ov_file")" || true
      [ -n "$_ov_key" ] || _ic_die "overlay file has no key: $_ov_file"

      # Validate overlay key format (reject regex metacharacters).
      case "$_ov_key" in
        *"."*|*"^"*|*'$'*|*"["*|*"]"*|*"+"*|*"?"*|*"{"*|*"}"*|*"\\"*|*"|"*)
          _ic_die "overlay key contains invalid characters: $_ov_key" ;;
      esac

      # Check if key exists in resolved_f (exact first-field match).
      if awk -F'\t' -v k="$_ov_key" '$1==k { found=1; exit } END { exit !found }' "$resolved_f" 2>/dev/null; then
        # Replace the resolved path with the overlay path.
        local _ov_tmp="${resolved_f}.ovtmp"
        awk -F'\t' -v k="$_ov_key" -v p="$_ov_file" \
          '{ if ($1 == k) printf "%s\t%s\n", k, p; else print }' \
          "$resolved_f" > "$_ov_tmp"
        mv -f "$_ov_tmp" "$resolved_f"
      else
        # Add to resolved_f and membership (candidate sprint).
        printf '%s\t%s\n' "$_ov_key" "$_ov_file" >> "$resolved_f"
        printf '%s\t%s\n' "$_ov_key" "$_IC_CANDIDATE" >> "$membership"
        printf '%s\n' "$_ov_key" >> "$all_keys_file"
      fi
    done <<< "$_IC_OVERLAY_FILES"
  fi

  # -------------------------------------------------------------------
  # Parse all story files and build consolidated data.
  # One awk reads all story files and writes epics, adj, directed.
  # The shell then walks all_keys_file for the first bad key across
  # all three kinds (missing file, unparseable, missing epic).
  # -------------------------------------------------------------------
  # Build ordered key → path list (one awk).
  local _ordered_kp="$tmpdir/ordered_kp.tsv"
  awk -F'\t' '
    FILENAME == ARGV[1] { order[++n]=$1; next }
    { path[$1]=$2 }
    END { for (i=1;i<=n;i++) printf "%s\t%s\n", order[i], (order[i] in path ? path[order[i]] : "") }
  ' "$all_keys_file" "$resolved_f" > "$_ordered_kp"

  # Check file existence (builtins only); collect parseable stories and
  # record missing keys for first-bad-key ordering.
  local _parseable="$tmpdir/parseable.tsv"
  local _missing_keys="$tmpdir/missing_keys.txt"
  : > "$_parseable"
  : > "$_missing_keys"
  local _ok_skey _ok_spath
  while IFS=$'\t' read -r _ok_skey _ok_spath; do
    [ -n "$_ok_skey" ] || continue
    if [ -z "$_ok_spath" ] || [ ! -f "$_ok_spath" ]; then
      printf '%s\n' "$_ok_skey" >> "$_missing_keys"
      continue
    fi
    printf '%s\t%s\n' "$_ok_skey" "$_ok_spath" >> "$_parseable"
  done < "$_ordered_kp"

  # Single awk parses all parseable stories into records:
  #   DEP<TAB>key<TAB>value, BLK<TAB>key<TAB>value, STATUS<TAB>key<TAB>closed<TAB>path<TAB>epic
  # A value is everything behind its tab; it can hold further tabs.
  # Zero bytes are dropped, as the shell does.
  # First epic line decides, also when it is empty (then "missing epic").
  local _story_data="$tmpdir/story_data.tsv"
  local _story_status="$tmpdir/story_status.tsv"
  local _story_awk_rc=0
  awk -v pf="$_parseable" '
    BEGIN {
      while ((getline line < pf) > 0) {
        n = split(line, parts, "\t")
        if (n >= 2) { nf++; fkey[nf] = parts[1]; fpath[nf] = parts[2] }
      }
      close(pf)
      for (fi = 1; fi <= nf; fi++) {
        cur_key = fkey[fi]; fp = fpath[fi]
        in_fm = 0; started = 0; field = ""; closed = 0; epic = ""; got_epic = 0
        while ((getline fline < fp) > 0) {
          if (fline ~ /^---[[:space:]]*$/) {
            if (!started) { started = 1; in_fm = 1; continue }
            else { closed = 1; break }
          }
          if (!in_fm) continue
          if (fline ~ /^depends_on:[[:space:]]*\[/) {
            sub(/^depends_on:[[:space:]]*\[/, "", fline); sub(/\][[:space:]]*$/, "", fline)
            nn = split(fline, items, /[[:space:]]*,[[:space:]]*/)
            for (ii = 1; ii <= nn; ii++) { v = items[ii]; gsub(/^["'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'[:space:]]+$/, "", v); if (v != "") printf "DEP\t%s\t%s\n", cur_key, v }
            field = ""; continue
          }
          if (fline ~ /^depends_on:[[:space:]]*$/) { field = "depends_on"; continue }
          if (fline ~ /^blocks:[[:space:]]*\[/) {
            sub(/^blocks:[[:space:]]*\[/, "", fline); sub(/\][[:space:]]*$/, "", fline)
            nn = split(fline, items, /[[:space:]]*,[[:space:]]*/)
            for (ii = 1; ii <= nn; ii++) { v = items[ii]; gsub(/^["'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'[:space:]]+$/, "", v); if (v != "") printf "BLK\t%s\t%s\n", cur_key, v }
            field = ""; continue
          }
          if (fline ~ /^blocks:[[:space:]]*$/) { field = "blocks"; continue }
          if (fline ~ /^epic:[[:space:]]*/) {
            if (!got_epic) {
              v = fline; sub(/^epic:[[:space:]]*/, "", v); gsub(/^["'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'[:space:]]+$/, "", v)
              epic = v; got_epic = 1
            }
            field = ""; continue
          }
          if (field != "" && fline ~ /^[[:space:]]*-[[:space:]]/) {
            v = fline; sub(/^[[:space:]]*-[[:space:]]*/, "", v); gsub(/^["'"'"'"'"'"'[:space:]]+|["'"'"'"'"'"'[:space:]]+$/, "", v)
            if (v != "") { if (field == "depends_on") printf "DEP\t%s\t%s\n", cur_key, v; else if (field == "blocks") printf "BLK\t%s\t%s\n", cur_key, v }
            continue
          }
          if (field != "" && fline ~ /^[^[:space:]]/) field = ""
          if (field != "" && fline ~ /^[[:space:]]/ && fline !~ /^[[:space:]]*-/) field = ""
        }
        close(fp)
        printf "STATUS\t%s\t%s\t%s\t%s\n", cur_key, (closed ? "yes" : "no"), fp, epic
      }
    }
  ' /dev/null | tr -d '\000' > "$_story_data" || _story_awk_rc=$?
  if [ "$_story_awk_rc" -ne 0 ]; then
    _ic_die "story parsing failed (awk exit $_story_awk_rc)"
  fi

  # Split the records: graph edges, epics, status, and references to keys
  # in no sprint (a reference with a regex sign goes to a file of its own).
  local _ext_raw="$tmpdir/ext_refs_raw.txt" _ext_pattern="$tmpdir/ext_refs_pattern.txt"
  : > "$_story_status"
  : > "$_ext_raw"
  : > "$_ext_pattern"
  awk -F'\t' -v epics_out="$epics_f" -v adj_out="$adj_f" -v directed_out="$directed_f" \
    -v status_out="$_story_status" -v ext_out="$_ext_raw" -v pattern_out="$_ext_pattern" '
    FILENAME == ARGV[1] { mem[$1] = 1; next }
    $1 == "STATUS" {
      print $2 "\t" $3 "\t" $4 "\t" $5 >> status_out
      if ($3 == "yes" && $5 != "") print $2 "\t" $5 >> epics_out
      next
    }
    {
      v = substr($0, length($1) + length($2) + 3)
      gsub(/^\t+|\t+$/, "", v)
      if (v == "") next
      print $2 "\t" v "\n" v "\t" $2 >> adj_out
      if ($1 == "DEP") print $2 "\t" v >> directed_out
      else print v "\t" $2 >> directed_out
      if (v in mem) next
      if (v ~ /[.*^$+?{}|\\()\[\]]/) print v >> pattern_out
      else print v >> ext_out
    }
  ' "$membership" "$_story_data" || _ic_die "story parsing failed (awk exit $?)"

  # Find the first bad key in key order across all three kinds.
  # Read status once into awk alongside missing keys and ordered keys.
  local _first_bad_msg=""
  _first_bad_msg="$(awk -F'\t' '
    FILENAME==ARGV[1] { missing[$1]=1; next }
    FILENAME==ARGV[2] { closed[$1]=$2; spath[$1]=$3; epic[$1]=$4; next }
    {
      key=$1; path=$2
      if (key in missing) { printf "missing file: %s", key; exit }
      if (!(key in closed)) { printf "unparseable file: %s", path; exit }
      if (closed[key] != "yes") { printf "unparseable file: %s", spath[key]; exit }
      if (epic[key] == "") { printf "missing epic: %s", spath[key]; exit }
    }
  ' "$_missing_keys" "$_story_status" "$_ordered_kp")"
  if [ -n "$_first_bad_msg" ]; then
    # For unparseable files, run the old parser once to match its stderr.
    case "$_first_bad_msg" in
      "unparseable file: "*)
        local _bad_path="${_first_bad_msg#unparseable file: }"
        _ic_parse_story_frontmatter "$_bad_path" >/dev/null || true
        ;;
    esac
    _ic_die "$_first_bad_msg"
  fi

  # External references: a reference with a regex-special character is
  # used as a pattern on the membership first.
  sort -u "$_ext_raw" > "$tmpdir/ext_refs.txt"
  sort -u "$_ext_pattern" | while IFS= read -r _sr; do
    [ -n "$_sr" ] || continue
    if /usr/bin/grep -q "^${_sr}	" "$membership" 2>/dev/null; then
      continue
    fi
    printf '%s\n' "$_sr" >> "$tmpdir/ext_refs.txt"
  done

  # A reference is known when the epics file, a shard or a story file has
  # it. Plain keys are looked up together, each source read once; any other
  # text is looked up one by one, below.
  if [ -s "$tmpdir/ext_refs.txt" ]; then
    local _open="$tmpdir/open_keys.txt" _open_next="$tmpdir/open_keys_next.txt"
    local _other_refs="$tmpdir/other_refs.txt" _ref_rc=0
    : > "$_open"
    : > "$_other_refs"
    awk -v plain="$_open" -v other="$_other_refs" '
      /^E[0-9]+-S[0-9]+$/ { print > plain; next }
      { print > other }
    ' "$tmpdir/ext_refs.txt" || _ref_rc=$?
    if [ -s "$_open" ] && [ -f "$epics_file" ]; then
      printf '%s\n' "$epics_file" | _ic_keys_not_in_files "$_open" > "$_open_next" || _ref_rc=$?
      mv -f "$_open_next" "$_open"
    fi
    if [ -s "$_open" ] && [ -d "$shards_dir" ]; then
      { find "$shards_dir/" -type f 2>/dev/null || true; } \
        | _ic_keys_not_in_files "$_open" > "$_open_next" || _ref_rc=$?
      mv -f "$_open_next" "$_open"
    fi
    if [ -s "$_open" ]; then
      _ic_keys_without_story_file "$_open" > "$_open_next" || _ref_rc=$?
      mv -f "$_open_next" "$_open"
    fi
    [ "$_ref_rc" -eq 0 ] || _ic_die "reference lookup failed (exit $_ref_rc)"

    # Report the first unknown one in key order.
    local ext_key
    while IFS= read -r ext_key; do
      [ -n "$ext_key" ] || continue
      if [[ "$ext_key" =~ ^E[0-9]+-S[0-9]+$ ]] \
         || ! _ic_is_known_key "$ext_key" "$epics_file" "$shards_dir"; then
        _ic_die "unknown key: $ext_key"
      fi
    done < <(sort -u "$_open" "$_other_refs")
  fi

  # -------------------------------------------------------------------
  # Catch-all epic set (for rule b).
  # -------------------------------------------------------------------
  local catch_all_set=""
  if [ -f "$epics_file" ] && [ -r "$epics_file" ]; then
    catch_all_set="$(catch_all_epics "$epics_file" "$shards_dir" 2>/dev/null)" || {
      _ic_die "unable to read dependency structure"
    }
  else
    _ic_die "unable to read dependency structure"
  fi
  # Write catch-all set to a file for awk consumption.
  local catch_all_f="$tmpdir/catch_all.txt"
  printf '%s\n' "$catch_all_set" > "$catch_all_f"

  # -------------------------------------------------------------------
  # Run ALL graph analysis in a single awk program.
  # Input files: membership.tsv, adj.tsv, directed.tsv, epics.tsv,
  #              catch_all.txt
  # Output: PASS/FAIL/WARN lines on stdout; STDERR lines prefixed with
  #         "STDERR:" so the shell can route them.
  # -------------------------------------------------------------------
  # _IC_GRAPH_AWK: test-only override for the graph-analysis awk command.
  local graph_awk="${_IC_GRAPH_AWK:-awk}"
  local awk_result awk_rc
  local _skip_key_ab="" _skip_sprint_ab=""
  if [ -n "$_IC_SKIP_KEY_SPRINT" ]; then
    _skip_key_ab="${_IC_SKIP_KEY_SPRINT%%:*}"
    _skip_sprint_ab="${_IC_SKIP_KEY_SPRINT#*:}"
  fi
  awk_result="$($graph_awk -F'\t' \
    -v candidate="$_IC_CANDIDATE" \
    -v active_list="$active_csv" \
    -v skip_key="$_skip_key_ab" \
    -v skip_sprint="$_skip_sprint_ab" \
  '
    # ---- Phase 1: load data ----
    FILENAME == ARGV[1] {
      # membership.tsv: KEY<TAB>SPRINT
      # R77: skip the carried-over key in the named sprint.
      if (skip_key != "" && $1 == skip_key && $2 == skip_sprint) next
      key_sprint[$1] = $2
      all_keys[$1] = 1
      if ($2 == candidate) cand_keys[$1] = 1
      next
    }
    FILENAME == ARGV[2] {
      # adj.tsv: FROM<TAB>TO (direction-agnostic)
      adj[$1] = (adj[$1] == "" ? $2 : adj[$1] SUBSEP $2)
      next
    }
    FILENAME == ARGV[3] {
      # directed.tsv: FROM<TAB>TO (depends_on direction)
      dir_adj[$1] = (dir_adj[$1] == "" ? $2 : dir_adj[$1] SUBSEP $2)
      next
    }
    FILENAME == ARGV[4] {
      # epics.tsv: KEY<TAB>EPIC
      key_epic[$1] = $2
      next
    }
    FILENAME == ARGV[5] {
      # catch_all.txt: one epic key per line
      if ($0 != "") catch_all[$0] = 1
      next
    }

    END {
      exit_code = 0

      # ---- BFS reachability from candidate (direction-agnostic) ----
      # Seeds: all candidate-sprint keys.
      bfs_n = 0
      for (k in cand_keys) {
        bfs_queue[bfs_n++] = k
        cand_reachable[k] = 1
      }
      qi = 0
      while (qi < bfs_n) {
        node = bfs_queue[qi++]
        if (adj[node] == "") continue
        split(adj[node], nbrs, SUBSEP)
        for (i in nbrs) {
          nb = nbrs[i]
          if (nb == "") continue
          if (!(nb in all_keys)) continue
          if (nb in cand_reachable) continue
          cand_reachable[nb] = 1
          bfs_queue[bfs_n++] = nb
        }
      }

      # ---- DFS cycle detection on directed graph ----
      # 0=white, 1=gray, 2=black
      for (k in all_keys) color[k] = 0

      for (start in all_keys) {
        if (color[start] != 0) continue
        # Iterative DFS using explicit stack.
        sp = 0
        stack[sp] = start
        stack_type[sp] = "enter"
        sp++
        while (sp > 0) {
          sp--
          cur = stack[sp]
          ctype = stack_type[sp]

          if (ctype == "exit") {
            color[cur] = 2
            continue
          }

          # "enter" type
          if (color[cur] == 2) continue
          if (color[cur] == 1) {
            # Re-entered a gray node from the stack — just mark it black.
            color[cur] = 2
            continue
          }

          color[cur] = 1
          # Push exit marker.
          stack[sp] = cur
          stack_type[sp] = "exit"
          sp++

          if (dir_adj[cur] != "") {
            split(dir_adj[cur], dnbrs, SUBSEP)
            for (i in dnbrs) {
              nb = dnbrs[i]
              if (nb == "") continue
              if (!(nb in all_keys)) continue
              if (color[nb] == 1) {
                # Back edge — cycle.
                # Build cycle path.
                cycle_path = nb " -> " cur " -> " nb
                if (nb in cand_reachable) {
                  printf "FAIL indeterminate: cycle detected: %s\n", cycle_path
                  printf "STDERR:FAIL indeterminate: cycle detected: %s\n", cycle_path
                  exit 1
                } else {
                  # Unreachable cycle — warning only.
                  cyc_sprint = key_sprint[nb]
                  printf "WARN cycle (unreachable from candidate): %s (%s)\n", cycle_path, cyc_sprint
                }
              } else if (color[nb] == 0) {
                dfs_parent[nb] = cur
                stack[sp] = nb
                stack_type[sp] = "enter"
                sp++
              }
            }
          }
        }
      }

      # ---- Per-active-sprint rule evaluation ----
      n_active = split(active_list, active_arr, /,/)

      for (ai = 1; ai <= n_active; ai++) {
        act = active_arr[ai]
        rule_a_fail = 0
        rule_a_diag = ""
        rule_b_fail = 0
        rule_b_diag = ""

        # Collect active sprint keys for this comparison.
        delete act_keys
        for (k in all_keys) {
          if (key_sprint[k] == act) act_keys[k] = 1
        }

        # ---- Rule (a): BFS from each candidate story individually ----
        # Individual BFS per candidate key so the reported path is the
        # full chain from the originating candidate story.
        found_target = ""
        for (ck in cand_keys) {
          if (rule_a_fail) break
          delete bfs_v
          delete bfs_par
          delete ra_q
          bn = 0
          ra_q[bn++] = ck
          bfs_v[ck] = 1
          rqi = 0
          while (rqi < bn) {
            node = ra_q[rqi++]
            if (node != ck && (node in act_keys)) {
              rule_a_fail = 1
              found_target = node
              break
            }
            if (adj[node] == "") continue
            split(adj[node], nbrs, SUBSEP)
            for (i in nbrs) {
              nb = nbrs[i]
              if (nb == "") continue
              if (!(nb in all_keys)) continue
              if (nb in bfs_v) continue
              bfs_v[nb] = 1
              bfs_par[nb] = node
              ra_q[bn++] = nb
            }
          }
        }

        if (rule_a_fail && found_target != "") {
          # Build path by tracing parents.
          path = found_target
          trace = found_target
          while (trace in bfs_par) {
            path = bfs_par[trace] " -> " path
            trace = bfs_par[trace]
          }
          rule_a_diag = "FAIL rule (a): " path " (" candidate " -> " act ")"
        }

        # ---- Rule (b): Epic-set intersection ----
        delete cand_epics
        delete act_epics
        for (k in cand_keys) {
          e = key_epic[k]
          if (e != "") cand_epics[e] = 1
        }
        for (k in act_keys) {
          e = key_epic[k]
          if (e != "") act_epics[e] = 1
        }

        shared = ""
        exempted = ""
        for (e in cand_epics) {
          if (e in act_epics) {
            if (e in catch_all) {
              exempted = (exempted == "" ? e : exempted ", " e)
            } else {
              shared = (shared == "" ? e : shared ", " e)
            }
          }
        }

        if (shared != "") {
          rule_b_fail = 1
          rule_b_diag = "FAIL rule (b): shared epic " shared " between " candidate " and " act
          if (exempted != "") {
            rule_b_diag = rule_b_diag "; exempted catch-all: " exempted
          }
        }

        # ---- Emit results ----
        if (rule_a_fail) {
          printf "%s\n", rule_a_diag
          printf "STDERR:%s\n", rule_a_diag
          exit_code = 1
        }
        if (rule_b_fail) {
          printf "%s\n", rule_b_diag
          printf "STDERR:%s\n", rule_b_diag
          exit_code = 1
        }
        if (!rule_a_fail && !rule_b_fail) {
          printf "PASS rules (a),(b): %s vs %s\n", candidate, act
        }
      }

      exit exit_code
    }
  ' "$membership" "$adj_f" "$directed_f" "$epics_f" "$catch_all_f" \
    2>/dev/null)" && awk_rc=0 || awk_rc=$?

  # If awk crashed or exited non-zero without emitting STDERR: markers,
  # fail closed — never silently pass on an internal error.
  if [ "$awk_rc" -ne 0 ]; then
    case "$awk_result" in
      *"STDERR:"*) ;; # awk signalled a rule failure — handled below
      *)
        _ic_die "unable to read dependency structure"
        ;;
    esac
  fi

  # Validate the zero-exit path: every candidate-vs-active comparison must
  # have produced at least one verdict line (PASS or FAIL). A truncated or
  # empty result from the graph analysis silently passes activation without
  # this guard. Line-by-line exact matching prevents prefix-related sprint
  # ids (sprint-90 vs sprint-900) from satisfying each other.
  if [ "$awk_rc" -eq 0 ]; then
    local expected_id
    while IFS= read -r expected_id; do
      [ -n "$expected_id" ] || continue
      local _ic_covered=0
      local _ic_vline
      while IFS= read -r _ic_vline; do
        [ -n "$_ic_vline" ] || continue
        # PASS line: exact match on the full formatted line.
        if [ "$_ic_vline" = "PASS rules (a),(b): ${_IC_CANDIDATE} vs ${expected_id}" ]; then
          _ic_covered=1; break
        fi
        # FAIL rule (a): ... (<candidate> -> <active>)
        # The active id is the last token before the closing paren.
        case "$_ic_vline" in
          "FAIL rule (a):"*"(${_IC_CANDIDATE} -> ${expected_id})")
            _ic_covered=1; break ;;
        esac
        # FAIL rule (b): ... between <candidate> and <active>
        # or: ... between <candidate> and <active>; exempted ...
        case "$_ic_vline" in
          "FAIL rule (b):"*"between ${_IC_CANDIDATE} and ${expected_id}"|\
"FAIL rule (b):"*"between ${_IC_CANDIDATE} and ${expected_id};"*)
            _ic_covered=1; break ;;
        esac
      done <<< "$awk_result"
      if [ "$_ic_covered" -eq 0 ]; then
        _ic_die "incomplete independence result"
      fi
    done <<< "$active_ids"
  fi

  # Route awk output: lines starting with "STDERR:" go to stderr (without prefix),
  # all other lines go to stdout.
  local line
  while IFS= read -r line; do
    case "$line" in
      STDERR:*)
        printf '%s\n' "${line#STDERR:}" >&2
        ;;
      *)
        printf '%s\n' "$line"
        ;;
    esac
  done <<< "$awk_result"

  # -------------------------------------------------------------------
  # Rules (c)/(d): Touch-set overlap + planning-artifact exclusivity
  # -------------------------------------------------------------------
  local cd_rc=0
  _ic_run_rules_cd "$_IC_CANDIDATE" "$active_csv" "$membership" "$resolved_f" "$tmpdir" || cd_rc=$?

  # Final exit code: non-zero if ANY rule set failed.
  local final_rc=0
  if [ "$awk_rc" -ne 0 ] || [ "$cd_rc" -ne 0 ]; then
    final_rc=1
  fi
  exit "$final_rc"
}

# Run main only when executed as a script (not sourced).
if [ "${BASH_SOURCE[0]}" = "$0" ] || [ "${BASH_SOURCE[0]}" = "${0##*/}" ]; then
  main "$@"
fi
