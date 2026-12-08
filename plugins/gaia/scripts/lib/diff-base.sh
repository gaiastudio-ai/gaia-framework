#!/usr/bin/env bash
# diff-base.sh — shared diff-base helpers for the review gates.
#
# The review gates diff a story's branch against the project's integration
# branch. A project that has no remote yet (a first-day project) only has
# local branches, so a base that is looked up on the remote alone is never
# found and the gates cannot run.
#
# Contract (SOURCED, not executed; bash 3.2 compatible):
#
#   diff_base_integration_ref <repo> <branch>...
#     Prints the first usable ref for the given branch names, trying for each
#     name the remote-tracking ref origin/<name> first and then the local
#     branch <name>. A local branch that is currently checked out is skipped:
#     it is HEAD itself and can never be its own diff base. Returns 1 when no
#     name resolves.
#
#   diff_base_has_remote <repo>
#     Returns 0 when the repository has at least one remote configured.
#
#   diff_base_empty_tree <repo>
#     Prints the id of the empty tree, the base used to diff from the start
#     of history (every file in the history is part of the change).

diff_base_integration_ref() {
  local repo="$1" name current
  shift
  current="$(git -C "$repo" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
  for name in "$@"; do
    [ -n "$name" ] || continue
    if git -C "$repo" rev-parse --verify --quiet "refs/remotes/origin/$name^{commit}" >/dev/null 2>&1; then
      printf 'origin/%s\n' "$name"
      return 0
    fi
    if [ "$name" != "$current" ] \
       && git -C "$repo" rev-parse --verify --quiet "refs/heads/$name^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "$name"
      return 0
    fi
  done
  return 1
}

diff_base_has_remote() {
  local remotes
  remotes="$(git -C "$1" remote 2>/dev/null)" || return 1
  [ -n "$remotes" ]
}

diff_base_empty_tree() {
  git -C "$1" hash-object -t tree /dev/null
}
