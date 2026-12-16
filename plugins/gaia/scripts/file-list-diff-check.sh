#!/usr/bin/env bash
# file-list-diff-check.sh — GAIA shared review-skill script
#
# Compares the story File List section (`## File List` or `### File List`)
# against `git diff --name-only`
# (against the configured base branch) and emits a divergence Warning in
# machine-parseable form when files differ. The check is non-blocking: if
# the workspace is not a git repository, or if HEAD is detached, the script
# emits a stderr warning and exits 0.
#
# Output (stdout) — single-line JSON when divergence is observed, empty
# otherwise:
#
#   {"warning":"file-list-divergence","reason":"<reason>",
#    "missing_from_file_list":[...],"extra_in_file_list":[...]}
#
# Reasons:
#   no-file-list       — story has no File List section
#   empty-file-list    — section exists but contains zero file entries
#   divergence         — entries differ between story and git diff
#
# Invocation:
#   file-list-diff-check.sh --story-file <path> [--base <branch>] [--repo <dir>]
#   file-list-diff-check.sh --help
#
# Exit codes:
#   0  — success (warning may have been emitted to stdout)
#   1  — caller error (missing/unknown flag, missing required arg)
#

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="file-list-diff-check.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/lib/diff-base.sh
. "$SCRIPT_DIR/lib/diff-base.sh" || { printf '%s: cannot load lib/diff-base.sh\n' "$SCRIPT_NAME" >&2; exit 1; }

die() {
  local rc="$1"; shift
  printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit "$rc"
}

usage() {
  cat <<EOF
$SCRIPT_NAME — File List vs git-diff divergence check

Usage:
  $SCRIPT_NAME --story-file <path> [--base <branch>] [--repo <dir>]
  $SCRIPT_NAME --help

Options:
  --story-file <path>  Path to story markdown (must contain File List section) (required)
  --base <branch>      Branch to diff against (default: main). A plain branch
                       name is tried first, then main and master, each on
                       origin and then locally; a branch whose commit is HEAD
                       is skipped. With no remote and none of them, all
                       tracked files present at HEAD are compared.
                       origin/<branch>, refs/remotes/origin/<branch> and
                       refs/heads/<branch> are used exactly: if that ref is
                       missing the check is skipped. Tags and commits are
                       not supported as a base.
  --repo <dir>         Repository root (default: current directory)
  --help               Show this help and exit 0
EOF
}

STORY=""
BASE=""
REPO=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --story-file)  [ "$#" -ge 2 ] || die 1 "--story-file requires a path"; STORY="$2"; shift 2 ;;
    --base)        [ "$#" -ge 2 ] || die 1 "--base requires a branch";     BASE="$2";  shift 2 ;;
    --repo)        [ "$#" -ge 2 ] || die 1 "--repo requires a directory";  REPO="$2";  shift 2 ;;
    -h|--help)     usage; exit 0 ;;
    *)             die 1 "unknown argument: $1" ;;
  esac
done

[ -n "$STORY" ] || die 1 "missing required --story-file <path>"
[ -r "$STORY" ] || die 1 "story file not readable: $STORY"

# --- 1. Extract File List section from story markdown ---
# Section runs from `## File List` or `### File List` (the canonical
# story-template heading level) until the next heading of the same or higher
# level, or EOF. An H3 section ends at `#`, `##` or `###`; an H2 section
# ends at `#` or `##`. File entries are markdown list items beginning with
# `-` or `*`. Backtick-quoted code spans are stripped.

extract_file_list() {
  awk '
    BEGIN { in_section = 0; level = 0 }
    /^###[[:space:]]+[Ff]ile [Ll]ist[[:space:]]*$/ { in_section = 1; level = 3; next }
    /^##[[:space:]]+[Ff]ile [Ll]ist[[:space:]]*$/  { in_section = 1; level = 2; next }
    in_section && level == 3 && /^###?[[:space:]]/ { in_section = 0 }
    in_section && level == 3 && /^#[[:space:]]/    { in_section = 0 }
    in_section && level == 2 && /^##?[[:space:]]/  { in_section = 0 }
    in_section { print }
  ' "$STORY"
}

# Lines like "- `path/to/file.ts` — comment" or "* path".
# Strip leading dash/star + spaces, strip backticks, strip everything
# after the first whitespace (file paths must not contain spaces in the
# canonical File List; spaces are tolerated only when wrapped in backticks).
parse_file_entries() {
  extract_file_list \
    | grep -E '^[[:space:]]*[-*][[:space:]]+' \
    | sed -E 's/^[[:space:]]*[-*][[:space:]]+//; s/`//g' \
    | awk '{
        # If the line starts with a quoted path with spaces, take the entire
        # remainder up to the first em-dash separator (—, --, or end-of-line);
        # otherwise take the first whitespace-delimited token.
        line = $0
        # Strip trailing comment after em-dash or " -- ".
        sub(/[[:space:]]+(—|--|—).*$/, "", line)
        # Trim leading/trailing whitespace.
        sub(/^[[:space:]]+/, "", line); sub(/[[:space:]]+$/, "", line)
        # Strip a trailing parenthesised annotation such as " (modified)",
        # " (new)" or " (deleted)". It must be separated from the path by
        # whitespace, so a path that itself ends in ")" is kept.
        sub(/[[:space:]]+\([^()]*\)$/, "", line)
        sub(/[[:space:]]+$/, "", line)
        if (length(line) > 0) print line
      }'
}

FILE_LIST_SECTION="$(extract_file_list || true)"

# --- 2. Detect missing or empty File List ---
if [ -z "$(printf '%s' "$FILE_LIST_SECTION" | tr -d '[:space:]')" ]; then
  if ! grep -Eq '^#{2,3}[[:space:]]+[Ff]ile [Ll]ist[[:space:]]*$' "$STORY"; then
    printf '{"warning":"file-list-divergence","reason":"no-file-list","missing_from_file_list":[],"extra_in_file_list":[]}\n'
  else
    printf '{"warning":"file-list-divergence","reason":"empty-file-list","missing_from_file_list":[],"extra_in_file_list":[]}\n'
  fi
  exit 0
fi

FILE_LIST_ENTRIES="$(parse_file_entries || true)"
if [ -z "$(printf '%s' "$FILE_LIST_ENTRIES" | tr -d '[:space:]')" ]; then
  printf '{"warning":"file-list-divergence","reason":"empty-file-list","missing_from_file_list":[],"extra_in_file_list":[]}\n'
  exit 0
fi

# --- 3. Run git diff --name-only against base ---
if [ -n "$REPO" ]; then
  cd "$REPO"
fi

if ! git rev-parse --git-dir >/dev/null 2>&1; then
  printf '%s: git diff unavailable — divergence check skipped (not in a git repository)\n' "$SCRIPT_NAME" >&2
  exit 0
fi

# Resolve the base (lib/diff-base.sh). A qualified --base (origin/<branch>,
# refs/remotes/origin/<branch>, refs/heads/<branch>) is used exactly, or the
# check is skipped; a tag or a commit is unsupported. A plain branch name is
# tried first, then main and master, each on origin and then locally. HEAD is
# never its own base. With no remote and no base branch, the empty tree is
# used and the comparison covers all tracked files present at HEAD
# (announced).
BASE_REF=""
_resolved=""
_resolve_rc=1
if [ -n "$BASE" ]; then
  _resolve_rc=0
  _resolved="$(diff_base_explicit . "$BASE")" || _resolve_rc=$?
fi
if [ "$_resolve_rc" -eq 1 ]; then
  _resolve_rc=0
  _resolved="$(diff_base_resolve . "" "${BASE:-main}" main master)" || _resolve_rc=$?
fi
case "$_resolve_rc" in
  0)
    BASE_REF="$(printf '%s\n' "$_resolved" | cut -f1)"
    if [ "$(printf '%s\n' "$_resolved" | cut -f2)" = "empty-tree" ]; then
      printf '%s: no base branch and no remote; comparing all tracked files present at HEAD\n' "$SCRIPT_NAME" >&2
    fi
    ;;
  *)
    printf '%s: git diff unavailable — %s; divergence check skipped\n' "$SCRIPT_NAME" "$_resolved" >&2
    exit 0
    ;;
esac

# Get the list of files changed since BASE_REF (committed + uncommitted).
GIT_FILES_RAW="$(git diff --name-only "$BASE_REF" 2>/dev/null || true)"
GIT_FILES_UNCOMMITTED="$(git diff --name-only 2>/dev/null || true)"
GIT_FILES_UNTRACKED="$(git ls-files --others --exclude-standard 2>/dev/null || true)"

GIT_FILES="$(printf '%s\n%s\n%s\n' "$GIT_FILES_RAW" "$GIT_FILES_UNCOMMITTED" "$GIT_FILES_UNTRACKED" \
  | awk 'NF' | sort -u)"

# --- 4. Compute divergence ---
# Normalize entries: trim, sort -u
FILE_LIST_NORM="$(printf '%s\n' "$FILE_LIST_ENTRIES" | awk 'NF' | sort -u)"
GIT_NORM="$(printf '%s\n' "$GIT_FILES" | awk 'NF' | sort -u)"

# missing_from_file_list = in git but not in file list
MISSING="$(comm -23 <(printf '%s\n' "$GIT_NORM") <(printf '%s\n' "$FILE_LIST_NORM") || true)"
# extra_in_file_list = in file list but not in git
EXTRA="$(comm -13 <(printf '%s\n' "$GIT_NORM") <(printf '%s\n' "$FILE_LIST_NORM") || true)"

if [ -z "$(printf '%s' "$MISSING$EXTRA" | tr -d '[:space:]')" ]; then
  # No divergence — emit nothing.
  exit 0
fi

# Build JSON arrays without external tools.
to_json_array() {
  # to_json_array <newline-separated-list>
  local first=1
  printf '['
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    # Escape backslashes and double quotes.
    local esc
    esc="$(printf '%s' "$line" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')"
    if [ "$first" = 1 ]; then
      printf '"%s"' "$esc"
      first=0
    else
      printf ',"%s"' "$esc"
    fi
  done <<< "$1"
  printf ']'
}

MISSING_JSON="$(to_json_array "$MISSING")"
EXTRA_JSON="$(to_json_array "$EXTRA")"

printf '{"warning":"file-list-divergence","reason":"divergence","missing_from_file_list":%s,"extra_in_file_list":%s}\n' \
  "$MISSING_JSON" "$EXTRA_JSON"
exit 0
