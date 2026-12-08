#!/usr/bin/env bash
# diff-base.sh — shared diff-base policy for the review checks.
#
# The review checks diff a story's work against the project's integration
# branch. A project with no remote yet (a first-day project) only has local
# branches, so a base looked up on the remote alone is never found.
#
# Contract (SOURCED, not executed; bash 3.2 compatible):
#
#   diff_base_resolve <repo> <configured-branch> [<candidate-branch>...]
#
#   On success (exit 0) prints one line "<base-id><TAB><description>", where
#   <base-id> is a commit id read from a fully qualified, verified ref (never
#   a short name, so a tag cannot shadow a branch), or the empty-tree id.
#   The description is "ref <fully-qualified-ref>" or "empty-tree".
#   On failure prints one line with the reason and exits:
#     2  no usable base (the caller treats the result as incomplete)
#     3  the repository could not be inspected (the caller must stop)
#
#   Policy:
#   - A configured branch is authoritative: only that branch is tried, as
#     refs/remotes/origin/<branch> and then refs/heads/<branch>. If it is
#     missing, or the local branch is the checked-out commit, the result is
#     "no usable base". No other branch is ever substituted.
#   - Without a configured branch, each candidate is tried as
#     refs/remotes/origin/<name> and then refs/heads/<name>. A local branch
#     whose commit is HEAD (checked out, or a detached checkout at its tip)
#     is skipped: HEAD can never be its own base.
#   - Only when no candidate resolves AND the repository has no remote at
#     all is the empty tree returned: the diff then covers all tracked files
#     present at HEAD. Callers must announce this wider scope.
#   - A failed read of HEAD or of the remote list is an inspection failure
#     (exit 3), never read as "no remote".

diff_base_resolve() {
  local repo="$1" configured="$2" head oid ref name remotes
  shift 2
  head="$(git -C "$repo" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || {
    printf 'cannot read HEAD\n'
    return 3
  }
  if [ -n "$configured" ]; then
    for ref in "refs/remotes/origin/$configured" "refs/heads/$configured"; do
      oid="$(git -C "$repo" rev-parse --verify --quiet "$ref^{commit}" 2>/dev/null)" || continue
      if [ "$ref" = "refs/heads/$configured" ] && [ "$oid" = "$head" ]; then
        printf "base is the checked-out commit: configured branch '%s' is HEAD; work on a story branch\n" "$configured"
        return 2
      fi
      printf '%s\tref %s\n' "$oid" "$ref"
      return 0
    done
    printf "base ref not found: configured branch '%s' exists neither on origin nor locally\n" "$configured"
    return 2
  fi
  for name in "$@"; do
    [ -n "$name" ] || continue
    if oid="$(git -C "$repo" rev-parse --verify --quiet "refs/remotes/origin/$name^{commit}" 2>/dev/null)"; then
      printf '%s\tref refs/remotes/origin/%s\n' "$oid" "$name"
      return 0
    fi
    if oid="$(git -C "$repo" rev-parse --verify --quiet "refs/heads/$name^{commit}" 2>/dev/null)" \
       && [ "$oid" != "$head" ]; then
      printf '%s\tref refs/heads/%s\n' "$oid" "$name"
      return 0
    fi
  done
  remotes="$(git -C "$repo" remote 2>/dev/null)" || {
    printf 'cannot read the repository remotes\n'
    return 3
  }
  if [ -n "$remotes" ]; then
    printf 'base ref not found: no integration branch, and a remote is configured\n'
    return 2
  fi
  oid="$(git -C "$repo" hash-object -t tree /dev/null 2>/dev/null)" || {
    printf 'cannot compute the empty tree\n'
    return 3
  }
  printf '%s\tempty-tree\n' "$oid"
  return 0
}
