#!/usr/bin/env bash
# sprint-review-changed-suites.sh — Run the bats suites of the scripts a sprint
# changed. Meant for the sprint-review execution check, which runs a configured
# command but does not tell it which sprint is under review.
#
# How the suites are chosen (same input, same result):
#   1. Sprint:  the one sprint file whose status is `review`, or --sprint.
#   2. Commits: every commit reachable from --head with a `Refs <key>` or
#      `Story: <key>` line for one of the sprint's stories. Unmerged work is
#      not reachable from the head, so it does not count. A done story that no
#      commit names is an error: its suites would be left out unnoticed.
#   3. Scripts: the .sh, .bash and .bats files those commits changed that still
#      exist at the head.
#   4. Suites:  diff-select-tests.sh, as it is at the head, asked once per
#      script.
# Tests tagged hardware-dependent are left out, as in CI.
# The sprint, commits, scripts and suites are all printed before the run.
#
# Everything runs in a temporary clone at the head commit, so the state of the
# calling checkout does not matter and nothing in it changes.
#
# Usage (from inside the repository):
#   sprint-review-changed-suites.sh --head <commit> [--state-dir <dir>]
#                                   [--sprint <id>] [--no-commit <key>]...
#                                   [--jobs <n>] [--list]
#   --state-dir  folder with the sprint-status*.yaml files
#                (default: ../.gaia/state)
#   --no-commit  a done story that has no commit here, for example one that only
#                changed project configuration; repeat it for more stories
#   --jobs       suites to run at the same time (default 4; 1 when GNU parallel
#                is not installed)
#   --list       print the selection and stop
#
# Exit codes: 0 all suites passed, or there was nothing to run
#             1 a suite failed
#             2 the selection could not be made
#
# macOS /bin/bash 3.2 compatible.

set -uo pipefail

NAME="sprint-review-changed-suites"
say() { printf '%s: %s\n' "$NAME" "$*"; }
die() { printf '%s: ERROR: %s\n' "$NAME" "$*" >&2; exit 2; }

head_ref="" state_dir="../.gaia/state" sprint="" jobs=4 list_only=0 exempt=" "
while [ $# -gt 0 ]; do
  case "$1" in
    --head|--state-dir|--sprint|--no-commit|--jobs)
      [ $# -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --head) head_ref="$2" ;;
        --state-dir) state_dir="$2" ;;
        --sprint) sprint="$2" ;;
        --no-commit) exempt="$exempt$2 " ;;
        --jobs) jobs="$2" ;;
      esac
      shift 2 ;;
    --list) list_only=1; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$head_ref" ] || die "--head is required"
case "$jobs" in ''|0*|*[!0-9]*) die "--jobs must be a positive number" ;; esac
for tool in git yq bats; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is not installed"
done

# --- 1. Sprint ---------------------------------------------------------------

[ -d "$state_dir" ] || die "no such folder: $state_dir"
sprint_file="" found=""
for f in "$state_dir"/sprint-status-*.yaml "$state_dir"/sprint-status.yaml; do
  [ -f "$f" ] || continue
  id="$(yq -r '.sprint_id // ""' "$f")" || die "cannot read $f"
  if [ -n "$sprint" ]; then
    [ "$id" = "$sprint" ] || continue
  else
    st="$(yq -r '.status // ""' "$f")" || die "cannot read $f"
    [ "$st" = "review" ] || continue
  fi
  # sprint-status.yaml can be a copy of a per-sprint file; count it once.
  [ "$id" = "$found" ] && continue
  [ -z "$found" ] || die "more than one sprint is in review ($found, $id); use --sprint"
  found="$id" sprint_file="$f"
done
if [ -z "$sprint_file" ]; then
  [ -z "$sprint" ] || die "no sprint file for $sprint in $state_dir"
  die "no sprint is in review in $state_dir; use --sprint"
fi
keys="$(yq -r '.stories[].key' "$sprint_file")" || die "cannot read the stories of $sprint_file"
[ -n "$keys" ] || die "$sprint_file lists no stories"

# --- 2. Commits --------------------------------------------------------------

head_sha="$(git rev-parse --verify --quiet "$head_ref^{commit}")" \
  || die "commit not found: $head_ref"
say "sprint $found, head $head_sha"

changed="" unnamed=""
for key in $keys; do
  case "$key" in *[!A-Za-z0-9-]*) die "unexpected story key: $key" ;; esac
  commits="$(git log -E --format=%H \
    --grep="^(Refs|Story):? (.*[^A-Za-z0-9-])?$key([^A-Za-z0-9-]|\$)" "$head_sha")" \
    || die "cannot read the history of $head_sha"
  if [ -z "$commits" ]; then
    case "$exempt" in
      *" $key "*) say "$key: no commit names this story (accepted by --no-commit)"; continue ;;
    esac
    st="$(K="$key" yq -r '.stories[] | select(.key == strenv(K)) | .status' "$sprint_file")" \
      || die "cannot read the status of $key"
    say "$key: no commit names this story (status: $st)"
    [ "$st" != "done" ] || unnamed="$unnamed $key"
    continue
  fi
  for c in $commits; do
    say "$key: commit $c"
    files="$(git diff --name-only --no-renames "$c^1" "$c")" || die "cannot diff $c"
    changed="$changed$files
"
  done
done

[ -z "$unnamed" ] || die "no commit names these done stories:$unnamed. Their suites cannot be \
chosen. Name a story with --no-commit only if it has no commit in this repository."

# --- 3. Scripts --------------------------------------------------------------

work="$(mktemp -d "${TMPDIR:-/tmp}/$NAME.XXXXXX")" || die "cannot make a temporary folder"
cleanup() { cd / && rm -rf "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

repo="$(git rev-parse --path-format=absolute --git-common-dir)" || die "not in a git repository"
git clone -q --shared --no-checkout "$repo" "$work/repo" || die "cannot clone $repo"
cd "$work/repo" || die "cannot enter the clone"
# git ignores --shared when the calling repository is shallow, and then copies
# only its branches. Get the head commit itself in that case.
git cat-file -e "$head_sha^{commit}" 2>/dev/null \
  || git fetch -q --no-tags "$repo" "$head_sha" || die "cannot get $head_sha"
git -c advice.detachedHead=false checkout -q --detach "$head_sha" || die "cannot check out $head_sha"

scripts="$(printf '%s' "$changed" | grep -E '\.(sh|bash|bats)$' | LC_ALL=C sort -u \
  | while IFS= read -r f; do if [ -f "$f" ]; then printf '%s\n' "$f"; fi; done)"
if [ -z "$scripts" ]; then
  say "no script changed in $found; no bats suite to run"
  exit 0
fi

# --- 4. Suites ---------------------------------------------------------------

# The mapper compares a base commit with HEAD. To ask it about one script, give
# it a base that is the head commit without that script. Checking the diff first
# matters: the mapper falls back to HEAD~1 when its own diff fails.
mapper=.github/scripts/diff-select-tests.sh
[ -f "$mapper" ] || die "$mapper is missing at $head_sha"
commit_tree() {
  git -c user.name="$NAME" -c user.email="$NAME@localhost" -c commit.gpgsign=false \
    commit-tree "$@" -m probe </dev/null
}
suites=""
while IFS= read -r f; do
  git rm -q --cached -- "$f" \
    && tree="$(git write-tree)" \
    && base="$(commit_tree "$tree" -p "$head_sha")" \
    && probe="$(commit_tree "$head_sha^{tree}" -p "$base")" \
    && git read-tree "$head_sha" \
    && git update-ref --no-deref HEAD "$probe" \
    && [ "$(git -c core.quotePath=false diff --name-only "$base...HEAD")" = "$f" ] \
    || die "cannot prepare the comparison for $f"
  picked="$(bash "$mapper" "$base")" || die "$mapper failed for $f"
  picked="$(printf '%s\n' "$picked" | grep '\.bats$' || true)"
  if [ -n "$picked" ]; then
    say "$f -> $(printf '%s' "$picked" | tr '\n' ' ')"
    suites="$suites$picked
"
  else
    say "$f -> no suite mapped"
  fi
done <<LIST
$scripts
LIST
git update-ref --no-deref HEAD "$head_sha" || die "cannot return to $head_sha"

suites="$(printf '%s' "$suites" | LC_ALL=C sort -u)"
if [ -z "$suites" ]; then
  say "the changed scripts have no bats suite; nothing to run"
  exit 0
fi
say "$(printf '%s\n' "$suites" | wc -l | tr -d ' ') suites selected:"
printf '%s\n' "$suites"
[ "$list_only" -eq 0 ] || exit 0

set --
while IFS= read -r f; do set -- "$@" "$f"; done <<LIST
$suites
LIST
if [ "$jobs" -gt 1 ] && command -v parallel >/dev/null 2>&1; then
  set -- --jobs "$jobs" --no-parallelize-within-files "$@"
fi
# Same filter as CI: those tests measure the machine, not the change.
if bats --filter-tags '!hardware-dependent' "$@"; then
  say "PASSED"
  exit 0
fi
say "FAILED"
exit 1
