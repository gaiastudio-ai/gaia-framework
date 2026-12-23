#!/usr/bin/env bash
# check-changed-published-ids.sh — fail when a change adds an internal
# identifier to a published file that no other leak guard reads.
#
# Only lines ADDED between a base and a head commit are read, so identifiers
# that were already published never fail an unrelated change.
#
# Files read (paths relative to the repository root):
#   plugins/gaia/**/*.sh, *.bash   shell scripts
#   documentation/**/*.html, *.htm documentation pages
#   CHANGELOG.md, plugins/gaia/CHANGELOG.md
#
# Identifiers reported: story keys, and numbered functional, non-functional
# and security requirement ids.
#
# Not reported:
#   - patterns and templates: a regex character class or a printf format where
#     the digits would be, or a placeholder such as {story_key}. Only the
#     pattern itself is exempt; a real identifier on the same line still fails.
#   - files under a fixtures directory, and this script.
#   - lines moved unchanged: an added line is cancelled by an identical line
#     removed from a file this guard reads, one for one.
#   - the entries of allowed_identifiers below, each with its reason.
#
# Usage:
#   check-changed-published-ids.sh [--repo DIR] [--base REV] [--head REV]
#
#   --repo DIR   any directory in the repository (default: current directory)
#   --base REV   commit to compare against. To check a merged commit, pass its
#                first parent. Default: the merge-base of the head with the
#                pull request's target branch (origin/$GITHUB_BASE_REF).
#   --head REV   commit to check (default: HEAD)
#
# Exit codes:
#   0 — the added lines were scanned and hold no identifier
#   1 — at least one identifier found; each is printed as file:line: identifier
#   2 — the scan could not run (the message names the cause)
#
# Runs on bash 3.2 with BSD or GNU tools.

set -euo pipefail
LC_ALL=C
export LC_ALL

PROG="check-changed-published-ids"

die() {
  printf '%s: ERROR: %s\n' "$PROG" "$*" >&2
  exit 2
}

# The one place that defines what an identifier looks like.
ID_PATTERN='E[0-9]+-S[0-9]+|N?FR-([A-Z]+-)*[0-9]+|SR-([A-Z]+-)*[0-9]+'

# The documentation site's sample story key, held in parts so that this
# published file does not contain a story key itself.
SAMPLE_EPIC='E3'
SAMPLE_STORY='S7'

# One entry per line: <path prefix> <identifier> <reason>. The reason is
# required; the scan refuses to run without it.
allowed_identifiers() {
  cat <<LIST
documentation/ ${SAMPLE_EPIC}-${SAMPLE_STORY} the sample key every command page uses in its example invocations
LIST
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
repo="."
base=""
base_given=0
head="HEAD"

while [ $# -gt 0 ]; do
  case "$1" in
    --repo|--base|--head)
      [ $# -ge 2 ] || die "$1 needs a value"
      [ -n "$2" ] || die "$1 was given an empty value"
      case "$2" in -*) die "$1 was given an invalid value: $2" ;; esac
      case "$1" in
        --repo) repo="$2" ;;
        --base) base="$2"; base_given=1 ;;
        --head) head="$2" ;;
      esac
      shift 2
      ;;
    -h|--help)
      printf 'Usage: %s.sh [--repo DIR] [--base REV] [--head REV]\n' "$PROG"
      exit 0
      ;;
    *) die "unknown argument: $1" ;;
  esac
done

# ---------------------------------------------------------------------------
# Commits to compare
# ---------------------------------------------------------------------------
command -v git >/dev/null 2>&1 || die "git is not installed"
root="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" \
  || die "not a git work tree: $repo"

head_sha="$(git -C "$root" rev-parse --verify --quiet "${head}^{commit}")" \
  || die "cannot resolve the head commit: $head"

if [ "$base_given" -eq 1 ]; then
  base_sha="$(git -C "$root" rev-parse --verify --quiet "${base}^{commit}")" \
    || die "cannot resolve the base commit: $base"
else
  target="${GITHUB_BASE_REF:-}"
  [ -n "$target" ] \
    || die "no base commit: pass --base, or set GITHUB_BASE_REF to the pull request's target branch"
  target_sha="$(git -C "$root" rev-parse --verify --quiet "refs/remotes/origin/${target}^{commit}")" \
    || die "cannot resolve the target branch origin/${target}; fetch it with full history"
  base_sha="$(git -C "$root" merge-base "$target_sha" "$head_sha")" \
    || die "no merge-base between $head and origin/${target}; the checkout needs full history"
fi

[ "$base_sha" != "$head_sha" ] \
  || die "base and head are the same commit ($head_sha), so there is nothing to scan"
git -C "$root" cat-file -e "${head_sha}:plugins/gaia" 2>/dev/null \
  || die "the head commit has no plugins/gaia directory: $root"

# ---------------------------------------------------------------------------
# Diff
# ---------------------------------------------------------------------------
work="$(mktemp -d "${TMPDIR:-/tmp}/${PROG}.XXXXXX")" \
  || die "cannot create a temporary directory"
trap 'rm -rf "$work"' EXIT

allowed_identifiers > "$work/allowed"

# The whole tree is compared, not only the files of interest: with a path
# filter, a file renamed into scope would look new and all its lines added.
# The options pin the output format against user configuration and against
# attributes that would hide a file's text.
git -C "$root" -c core.quotePath=false diff \
  --unified=0 --inter-hunk-context=0 --no-color --no-ext-diff --no-textconv \
  --text --submodule=short --src-prefix=a/ --dst-prefix=b/ -M -l0 \
  "$base_sha" "$head_sha" -- > "$work/diff" 2> "$work/diff.err" \
  || die "git diff failed: $(cat "$work/diff.err")"

# ---------------------------------------------------------------------------
# Scan
# ---------------------------------------------------------------------------
# Hunk line counts, not line prefixes, decide what is content, so an added
# line that looks like a diff header cannot switch the file being read.
cat > "$work/scan.awk" <<'AWK'
function header_path(line,   p) {
  p = substr(line, 5)
  sub(/\t$/, "", p)
  if (p ~ /^".*"$/) p = substr(p, 2, length(p) - 2)
  if (p == "/dev/null") return ""
  return substr(p, 3)
}
function in_scope(p) {
  if (p ~ /(^|\/)fixtures\//) return 0
  if (p == "plugins/gaia/scripts/check-changed-published-ids.sh") return 0
  if (p == "CHANGELOG.md" || p == "plugins/gaia/CHANGELOG.md") return 1
  if (p ~ /^plugins\/gaia\/.*\.(sh|bash)$/) return 1
  return p ~ /^documentation\/.*\.html?$/
}
function allowed(p, id,   i) {
  for (i = 1; i <= n_allowed; i++)
    if (id == allow_id[i] && index(p, allow_path[i]) == 1) return 1
  return 0
}
# Collects the identifiers of one added line as candidate findings.
function scan(p, no, text,   pos, start, id, before, after) {
  pos = 1
  while (match(substr(text, pos), pattern)) {
    start = pos + RSTART - 1
    id = substr(text, start, RLENGTH)
    before = (start > 1) ? substr(text, start - 1, 1) : ""
    after = substr(text, start + RLENGTH)
    if (before ~ /[A-Za-z0-9]/) { pos = start + 1; continue }
    pos = start + length(id)
    # The number continues as a regex or a printf format: a pattern.
    if (after ~ /^(\[[0-9]-[0-9]|\[\[:digit:|\\d|%[0-9]*[ds])/) continue
    if (allowed(p, id)) continue
    n++
    f_path[n] = p; f_line[n] = no; f_id[n] = id; f_text[n] = text
  }
}
FILENAME == ARGV[1] {
  if (NF < 3) { bad = "an allowed identifier has no written reason: " $0; exit }
  n_allowed++; allow_path[n_allowed] = $1; allow_id[n_allowed] = $2
  next
}
old_left > 0 || new_left > 0 {
  mark = substr($0, 1, 1)
  if (mark == "\\") next
  if (mark == "-") {
    old_left--
    if (old_ok) removed[substr($0, 2)]++
  } else if (mark == "+") {
    new_left--
    if (new_ok) { lines++; scan(new_path, new_no, substr($0, 2)) }
    new_no++
  } else { old_left--; new_left--; new_no++ }
  next
}
/^diff --git / { old_path = ""; new_path = ""; old_ok = 0; new_ok = 0; next }
/^--- / { old_path = header_path($0); old_ok = in_scope(old_path); next }
/^\+\+\+ / {
  new_path = header_path($0); new_ok = in_scope(new_path)
  if (new_ok) files++
  next
}
/^@@ / {
  split($2, o, ","); split($3, w, ",")
  old_left = ($2 ~ /,/) ? o[2] + 0 : 1
  new_left = ($3 ~ /,/) ? w[2] + 0 : 1
  new_no = substr(w[1], 2) + 0
  next
}
END {
  if (bad == "" && (old_left > 0 || new_left > 0)) bad = "the diff ended early"
  if (bad != "") { print "error " bad; exit }
  print "scanned " (files + 0) " " (lines + 0)
  for (i = 1; i <= n; i++) {
    # Decide once per line, so two identifiers on it share one verdict.
    at = f_path[i] SUBSEP f_line[i]
    if (at != last) {
      last = at
      moved = 0
      if (removed[f_text[i]] > 0) { removed[f_text[i]]--; moved = 1 }
    }
    if (!moved) print f_path[i] ":" f_line[i] ": " f_id[i]
  }
}
AWK

awk -v pattern="$ID_PATTERN" -f "$work/scan.awk" "$work/allowed" "$work/diff" \
  > "$work/result" 2> "$work/scan.err" \
  || die "the scan failed: $(cat "$work/scan.err")"

summary=""
IFS= read -r summary < "$work/result" || true
case "$summary" in
  "scanned "*) ;;
  "error "*) die "the scan failed: ${summary#error }" ;;
  *) die "the scan produced no result" ;;
esac
counts="${summary#scanned }"
scope="${counts#* } added line(s) in ${counts%% *} published file(s), $(git -C "$root" rev-parse --short "$base_sha")..$(git -C "$root" rev-parse --short "$head_sha")"

found="$(($(wc -l < "$work/result") - 1))"
if [ "$found" -gt 0 ]; then
  sed 1d "$work/result"
  printf '%s: FAIL: %s internal identifier(s) in %s\n' "$PROG" "$found" "$scope" >&2
  printf 'Published files must not name internal story keys or requirement ids. Describe the behaviour instead, or use a placeholder such as {story_key}.\n' >&2
  exit 1
fi
printf '%s: OK: no internal identifier in %s\n' "$PROG" "$scope"
