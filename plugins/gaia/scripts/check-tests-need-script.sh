#!/usr/bin/env bash
# check-tests-need-script.sh — check that bats test files fail, and do not
# skip, when the script they test is missing.
#
# A test that skips without its script, or passes by accident, hides that the
# script is gone. This guard runs each test file twice in a temporary copy of a
# commit: with the script, where the file must pass, and without it, where
# every test must fail.
#
# The scripts and all other files are those of the head commit. The test files
# are those of the tree this guard is in. So a story that merged before its
# tests had this check can be checked with the later tests; see
# record-guard-run.sh, which runs a guard this way and records the result.
#
# Usage:
#   check-tests-need-script.sh --repo DIR --base REV --head REV \
#     -- <test file>=<script>...
#
#   --repo DIR   any directory of the repository
#   --base REV   commit before the change; must be an ancestor of the head
#   --head REV   commit to check
#   pair         a bats file and the script it tests, both relative to the
#                repository root
#
# Prints one line per pair. The output holds no path of the temporary copy and
# no time, so two runs over the same commits can be compared.
#
# Exit codes:
#   0 — every test file passes with its script and fails completely without it
#   1 — at least one does not, or a script is not in the head commit
#   2 — the check could not run (the message names the cause)
#
# Nothing is fetched or checked out. Runs on bash 3.2 with BSD or GNU tools.
# Needs git, tar and bats.

set -euo pipefail
LC_ALL=C
export LC_ALL
export GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

die() {
  printf 'check-tests-need-script: ERROR: %s\n' "$*" >&2
  exit 2
}

# split_pair <pair> — set TEST_FILE and SCRIPT; both must stay in the tree.
split_pair() {
  local path
  case "$1" in
    ?*=?*) ;;
    *) die "not a pair of paths: $1" ;;
  esac
  TEST_FILE="${1%%=*}"
  SCRIPT="${1#*=}"
  for path in "$TEST_FILE" "$SCRIPT"; do
    case "/$path/" in
      //*|*/../*) die "not a pair of paths inside the repository: $1" ;;
    esac
  done
}

# run_tests <result file> — run TEST_FILE in the copy; return the bats code.
# The settings of a bats process around this guard, and the caller's project,
# must not reach the tests.
run_tests() {
  (
    cd "$WORK/tree" || exit 2
    if [ -n "${BATS_LIBEXEC:-}" ]; then
      # An outer bats puts its internal directory first in PATH; "bats" there
      # is not the command.
      PATH=":$PATH:"
      while :; do
        case "$PATH" in
          *":$BATS_LIBEXEC:"*) PATH="${PATH%%":$BATS_LIBEXEC:"*}:${PATH#*":$BATS_LIBEXEC:"}" ;;
          *) break ;;
        esac
      done
      PATH="${PATH#:}"
      PATH="${PATH%:}"
    fi
    for name in ${!BATS_@} ${!GAIA_@} PROJECT_PATH PROJECT_ROOT CLAUDE_PROJECT_ROOT; do
      unset "$name"
    done
    export HOME="$WORK/home" TMPDIR="$WORK/tmp"
    exec bats --tap "$TEST_FILE"
  ) > "$1" 2>&1 < /dev/null
}

# check_pair — check TEST_FILE against SCRIPT and print the result line.
# Returns 1 when the check does not hold.
check_pair() {
  local with=failed total failed
  if [ ! -f "$WORK/tree/$SCRIPT" ]; then
    printf '%s: not in the head commit\n' "$SCRIPT"
    return 1
  fi
  mkdir -p "$(dirname "$WORK/tree/$TEST_FILE")"
  cp "$OWN/$TEST_FILE" "$WORK/tree/$TEST_FILE" || die "cannot copy $TEST_FILE"

  # At least one test must pass: a file that only skips shows nothing.
  if run_tests "$WORK/result" \
    && awk '/^ok / && !/ # skip/ { found = 1 } END { exit !found }' "$WORK/result"; then
    with=passed
  fi

  mv "$WORK/tree/$SCRIPT" "$WORK/aside" || die "cannot move $SCRIPT aside"
  run_tests "$WORK/result" || true
  mv "$WORK/aside" "$WORK/tree/$SCRIPT" || die "cannot put $SCRIPT back"
  total="$(awk '/^1\.\.[0-9]+$/ && !seen { print substr($0, 4); seen = 1 }' "$WORK/result")"
  total="${total:-0}"
  failed="$(awk '/^not ok / { n++ } END { print n + 0 }' "$WORK/result")"

  printf '%s: with script %s; without script %s of %s failed\n' \
    "$TEST_FILE" "$with" "$failed" "$total"
  [ "$with" = passed ] && [ "$total" -gt 0 ] && [ "$failed" -eq "$total" ]
}

REPO="" BASE="" HEAD_REV=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --repo|--base|--head)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"
      case "$1" in
        --repo) REPO="$2" ;;
        --base) BASE="$2" ;;
        --head) HEAD_REV="$2" ;;
      esac
      shift 2 ;;
    --) shift; break ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$REPO" ] || die "missing required --repo"
[ -n "$BASE" ] || die "missing required --base"
[ -n "$HEAD_REV" ] || die "missing required --head"
[ "$#" -gt 0 ] || die "no <test file>=<script> pair given after --"
command -v bats > /dev/null 2>&1 || die "bats is required"

TOP="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$TOP" ] \
  || die "not in a git work tree: $REPO"
base_id="$(git -C "$TOP" rev-parse --verify --quiet "$BASE^{commit}" 2>/dev/null)" \
  || die "the base $BASE is not a commit of the repository"
head_id="$(git -C "$TOP" rev-parse --verify --quiet "$HEAD_REV^{commit}" 2>/dev/null)" \
  || die "the head $HEAD_REV is not a commit of the repository"
[ "$base_id" != "$head_id" ] && git -C "$TOP" merge-base --is-ancestor "$base_id" "$head_id" \
  || die "the base $BASE is not an ancestor of the head $HEAD_REV"

OWN="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
for pair in "$@"; do
  split_pair "$pair"
  [ -f "$OWN/$TEST_FILE" ] || die "the test file is not in the tree of this guard: $TEST_FILE"
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/need-script-XXXXXX")" || die "cannot create a temporary directory"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/tree" "$WORK/tmp" "$WORK/home"
git -C "$TOP" archive "$head_id" > "$WORK/head.tar" && tar -xf "$WORK/head.tar" -C "$WORK/tree" \
  || die "cannot extract $HEAD_REV"

rc=0
for pair in "$@"; do
  split_pair "$pair"
  check_pair || rc=1
done
exit "$rc"
