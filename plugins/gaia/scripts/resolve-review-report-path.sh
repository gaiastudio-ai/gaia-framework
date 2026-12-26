#!/usr/bin/env bash
# resolve-review-report-path.sh — single-source resolver for review-report write paths.
#
# The gaia-run-all-reviews canonical table is the source of the BASENAME for each
# review type (type-first: code-review-{key}.md, qa-tests-{key}.md, etc.).
# This helper resolves the DIRECTORY the report should be written to, so all six
# review skills + review-summary-gen.sh agree without re-implementing path logic:
#
#   - NEW canonical home (per-story layout): the per-story `reviews/` subdir
#     `${IMPL}/epic-{slug}/{key}-{slug}/reviews/<basename>` when the story lives
#     in the new per-story layout (resolved via resolve-story-file.sh: a
#     story.md whose parent dir carries the key). The reviews/ dir is created.
#   - Legacy fallback: the flat `${IMPL}/<basename>` (read-compat during the
#     migration window; also the target when the story is still flat/legacy-nested).
#
# Resolution is deterministic and side-effect-light: it only `mkdir -p`s the
# per-story reviews/ dir on the NEW-layout path (so the caller can write there).
#
# Usage:
#   resolve-review-report-path.sh --key <story_key> --type <review-type> [--round <N>]
#   resolve-review-report-path.sh --help
#
# <review-type> is the type-first basename stem, e.g.:
#   code-review | qa-tests | security-review | test-automate-review |
#   test-review | performance-review
# The basename written is "<review-type>-<key>.md".
#
# --round keeps the reports of earlier review rounds: from round 2 on the
# basename is "<review-type>-<key>-pass<N>.md". Without --round, or with 1, it is
# the plain name. The findings register is one file per story and never suffixed.
#
# Stdout: the absolute-or-relative report path to write.
# Exit codes: 0 ok; 1 usage/arg error.

set -euo pipefail

# Canonical state-tree root.
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-}}}"
SCRIPT_NAME="resolve-review-report-path.sh"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
err() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die() { err "$*"; exit 1; }

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  cat <<'USAGE'
resolve-review-report-path.sh — resolve a review report's write path

Usage: resolve-review-report-path.sh --key <story_key> --type <review-type> [--round <N>]

Prints the per-story reviews/ path when the story is in the new layout, else
the flat implementation-artifacts/ path. Creates the per-story reviews/ dir on
the new-layout path. <review-type> is the type-first stem, e.g. code-review;
the basename is "<type>-<key>.md", or "<type>-<key>-pass<N>.md" for round N >= 2.
The findings register never gets a round suffix.
USAGE
  exit 0
fi

KEY="" RTYPE="" ROUND=1
while [ $# -gt 0 ]; do
  case "$1" in
    --key)  [ $# -ge 2 ] || die "--key requires a value";  KEY="$2";  shift 2 ;;
    --type) [ $# -ge 2 ] || die "--type requires a value"; RTYPE="$2"; shift 2 ;;
    --round)
      [ $# -ge 2 ] || die "--round requires a value"
      [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "--round must be a positive whole number, got '$2'"
      ROUND="$2"; shift 2 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$KEY" ]   || die "usage: --key <story_key> --type <review-type>"
[ -n "$RTYPE" ] || die "usage: --key <story_key> --type <review-type>"

# Resolve the implementation-artifacts root (mirrors resolve-story-file.sh).
if [ -n "${IMPLEMENTATION_ARTIFACTS:-}" ]; then
  IMPL="$IMPLEMENTATION_ARTIFACTS"
elif [ -d "${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/artifacts/implementation-artifacts" ]; then
  IMPL="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/artifacts/implementation-artifacts"
else
  IMPL="docs/implementation-artifacts"
fi

# Determine extension: .yaml for findings-register, .md for everything else.
case "$RTYPE" in
  findings-register) _ext=".yaml"; ROUND=1 ;;
  *)                 _ext=".md" ;;
esac
_pass=""
[ "$ROUND" = 1 ] || _pass="-pass${ROUND}"
basename_out="${RTYPE}-${KEY}${_pass}${_ext}"
flat_path="${IMPL}/${basename_out}"

# Try to resolve the story file; if it is in the NEW per-story layout
# (basename story.md, parent dir carries the key, no /stories/ segment), the
# canonical reviews/ home is the sibling reviews/ dir.
RESOLVER="$SCRIPT_DIR/resolve-story-file.sh"
story_file=""
if [ -x "$RESOLVER" ]; then
  story_file="$("$RESOLVER" "$KEY" 2>/dev/null || true)"
fi

if [ -n "$story_file" ]; then
  case "$story_file" in
    */stories/*) : ;;                     # legacy nested → flat fallback
    */story.md)
      story_dir="$(dirname "$story_file")"
      reviews_dir="${story_dir}/reviews"
      mkdir -p "$reviews_dir" 2>/dev/null || true
      if [ -d "$reviews_dir" ]; then
        printf '%s/%s\n' "$reviews_dir" "$basename_out"
        exit 0
      fi
      ;;
  esac
fi

# Fallback: flat implementation-artifacts path (legacy / migration window).
printf '%s\n' "$flat_path"
