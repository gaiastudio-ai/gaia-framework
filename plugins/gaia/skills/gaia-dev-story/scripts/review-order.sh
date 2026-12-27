#!/usr/bin/env bash
# review-order.sh — review-ordering helper for /gaia-dev-story
#
# Subcommands:
#   mode                                 Print the active review ordering mode.
#   ancestor-check --base <branch>       Verify the promotion base is an ancestor of HEAD.
#   assert-reviewed-head --story <file>  Assert clean tree and all review rows bound to HEAD.
#   check-layout --story <file>          Refuse a layout that cannot keep the tree clean.
#   check-layout --worktree-mode-only    Only the worktree-mode half, for use before a worktree exists.
#   find-worktree --story-key <key>      Print this story's worktree path.
#   branch-matches --story-key <key> --branch <name>
#                                        Decide whether a branch belongs to the story.
#   check-worktree --story-key <key> --path <dir>
#                                        Decide whether a work tree may be reviewed for the story.
#   commit-checkout --story-key <key> --commit <sha> [--remove]
#                                        Print (or remove) an unchanged checkout of a merged commit.
#   commit-checkout --story-key <key> --commit <sha> --from-worktree <dir> -- <command> [args]
#                                        Review-before-push order only: run the command with the path
#                                        of a temporary clean copy of the story worktree's last commit
#                                        as its last argument, then remove the copy.
#   merge-guard --story-key <key>        Allow or refuse review -> done for a pre-push story.
#
# Exit codes:
#   0 — ok
#   1 — refused (drift, mismatch, malformed Review Gate table, bad value, fetch failure,
#       unresolvable config, unsupported layout, no worktree, PR not verified merged)
#   2 — usage error
#   3 — skipped (code path outside any git work tree)
#   With --from-worktree, once the copy is made: the command's own exit code,
#   128 + signal number after an interrupt, or 4 when the copy could not be removed.

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="review-order.sh"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

# The six rows a complete Review Gate table must hold, exactly once each.
CANONICAL_GATES=(
  "Code Review"
  "QA Tests"
  "Security Review"
  "Test Automation"
  "Test Review"
  "Performance Review"
)

# ---------- Source shared libraries ----------

# shellcheck source=../../../scripts/lib/non-git-cwd-guard.sh
. "$PLUGIN_ROOT/scripts/lib/non-git-cwd-guard.sh"

# shellcheck source=../../../scripts/lib/review-gate-table.sh
. "$PLUGIN_ROOT/scripts/lib/review-gate-table.sh"

# ---------- Helpers ----------

_die() {
  printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit 1
}

_die_usage() {
  printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
  printf 'Usage: %s {mode|ancestor-check|assert-reviewed-head|check-layout|find-worktree|branch-matches|check-worktree|commit-checkout|merge-guard} [options]\n' "$SCRIPT_NAME" >&2
  exit 2
}

# Exit 3 when the code path is outside any git work tree (a bare repository has
# no work tree either). A path that does not exist is a broken setup, not a
# non-git workspace, so it is refused rather than skipped.
_require_git_work_tree() {
  local git_dir="$1" inside
  [ -d "$git_dir" ] || _die "code path is not a directory: $git_dir"
  inside="$(git -C "$git_dir" rev-parse --is-inside-work-tree 2>/dev/null)" || inside=""
  if [ "$inside" != "true" ]; then
    printf '%s: skipped (non-git CWD)\n' "$SCRIPT_NAME" >&2
    exit 3
  fi
}

# Print the team-shared config file the resolver would use, or nothing. The
# resolver walks up from its working directory only inside the git work tree
# when outside HOME, so a repo inside a non-git project root is walked here,
# from the code path, the same bounded way the promotion-chain guard does.
_discover_shared_config() {
  local root dir depth=0
  if [ -n "${GAIA_SHARED_CONFIG:-}" ]; then
    printf '%s\n' "$GAIA_SHARED_CONFIG"
    return 0
  fi
  for root in "${PROJECT_ROOT:-}" "${CLAUDE_PROJECT_ROOT:-}"; do
    [ -n "$root" ] || continue
    if [ -f "$root/.gaia/config/project-config.yaml" ]; then
      printf '%s\n' "$root/.gaia/config/project-config.yaml"
      return 0
    elif [ -f "$root/config/project-config.yaml" ]; then
      printf '%s\n' "$root/config/project-config.yaml"
      return 0
    fi
  done
  [ -z "${GAIA_NO_PROJECT_WALKUP:-}" ] || return 0
  dir="$(cd "${PROJECT_PATH:-.}" 2>/dev/null && pwd -P)" || return 0
  while [ "$depth" -lt 8 ]; do
    if [ -f "$dir/.gaia/config/project-config.yaml" ]; then
      printf '%s\n' "$dir/.gaia/config/project-config.yaml"
      return 0
    elif [ -f "$dir/config/project-config.yaml" ]; then
      printf '%s\n' "$dir/config/project-config.yaml"
      return 0
    fi
    [ "$dir" != "/" ] || return 0
    dir="$(dirname "$dir")"
    depth=$((depth + 1))
  done
}

# Run the resolver against the discovered project. Without an explicit root the
# discovered one is passed down, which also finds the machine-local overlay.
_resolve() {
  local cfg anchor
  cfg="$(_discover_shared_config)"
  case "$cfg" in
    ""|"${GAIA_SHARED_CONFIG:-///}"|"${PROJECT_ROOT:-///}"/*|"${CLAUDE_PROJECT_ROOT:-///}"/*)
      "$PLUGIN_ROOT/scripts/resolve-config.sh" "$@"
      return
      ;;
  esac
  anchor="$(dirname "$(dirname "$cfg")")"
  anchor="${anchor%/.gaia}"
  CLAUDE_PROJECT_ROOT="$anchor" "$PLUGIN_ROOT/scripts/resolve-config.sh" "$@"
}

# _awk_raw_key — extract review_before_merge from a single YAML file.
# Prints the raw value (unquoted) or empty if absent. Returns 1 on awk error.
_awk_raw_key() {
  local file="$1"
  [ -f "$file" ] || return 0
  awk '
    /^dev_story:/ {
      # Flow mapping on the same line?
      if (index($0, "review_before_merge:") > 0) {
        s = $0
        sub(/.*review_before_merge:[[:space:]]*/, "", s)
        sub(/[,}].*/, "", s)
        sub(/[[:space:]]*#.*/, "", s)
        gsub(/[[:space:]]/, "", s)
        # Strip surrounding quotes.
        gsub(/^["'"'"']+|["'"'"']+$/, "", s)
        print s
        exit
      }
      in_dev = 1
      next
    }
    in_dev && /^[^[:space:]#]/ { exit }
    in_dev && /^[[:space:]]+review_before_merge:/ {
      sub(/^[[:space:]]*review_before_merge:[[:space:]]*/, "")
      sub(/[[:space:]]*#.*/, "")
      gsub(/[[:space:]]/, "")
      # Strip surrounding quotes.
      gsub(/^["'"'"']+|["'"'"']+$/, "")
      print
      exit
    }
  ' "$file" 2>/dev/null
}

# Read the raw review_before_merge value from project config files without
# the full resolver.  Checks the shared config first, then the local overlay
# (global.yaml), with the local layer winning (last-write-wins, matching the
# resolver's merge order).
# Returns:
#   0 + prints the raw value  — key found (may be any string)
#   0 + prints ""             — key absent in both layers
#   1                         — no config file could be found or read
# This intentionally avoids the resolver so a resolver failure does not mask
# an explicit opt-in.
_raw_key_from_config() {
  local cfg val="" local_cfg="" local_val=""
  cfg="$(_discover_shared_config)" || return 1
  [ -n "$cfg" ] || return 1
  [ -f "$cfg" ] || return 1

  val="$(_awk_raw_key "$cfg")" || return 1

  # Check the local overlay (global.yaml). It sits beside the shared config.
  local cfg_dir
  cfg_dir="$(dirname "$cfg")"
  if [ -f "$cfg_dir/global.yaml" ]; then
    local_cfg="$cfg_dir/global.yaml"
  fi
  # Also honor the env override.
  [ -n "${GAIA_LOCAL_CONFIG:-}" ] && [ -f "${GAIA_LOCAL_CONFIG:-}" ] && local_cfg="$GAIA_LOCAL_CONFIG"
  if [ -n "$local_cfg" ]; then
    local_val="$(_awk_raw_key "$local_cfg")" || true
    # Local layer wins when non-empty.
    [ -z "$local_val" ] || val="$local_val"
  fi

  printf '%s\n' "$val"
}

# ---------- Subcommand: mode ----------
# Reads dev_story.review_before_merge from project config.
# Prints "pre-push" for true, "default" for false or empty, and also "default"
# when no config file exists anywhere, since then the key is absent.
# Exits non-zero for any other value and when the config cannot be resolved: a
# broken config must never read as the default order.

cmd_mode() {
  local val err_file err rc=0
  err_file="$(mktemp)" || _die "cannot create a temporary file"
  val="$(_resolve --field dev_story.review_before_merge 2>"$err_file")" || rc=$?
  err="$(cat "$err_file")"
  rm -f "$err_file"

  if [ "$rc" -ne 0 ]; then
    case "$err" in
      *"no config path"*) val="" ;;
      *"config file not found"*)
        if [ -n "${GAIA_SHARED_CONFIG:-}" ]; then
          _die "cannot resolve dev_story.review_before_merge: $err"
        fi
        val="" ;;
      *) _die "cannot resolve dev_story.review_before_merge: $err" ;;
    esac
  fi

  # Trim whitespace.
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"

  case "$val" in
    true)  printf 'pre-push\n' ;;
    false|"") printf 'default\n' ;;
    *)
      printf '%s: invalid value for dev_story.review_before_merge: '\''%s'\'' (allowed: true, false)\n' \
        "$SCRIPT_NAME" "$val" >&2
      exit 1
      ;;
  esac
}

# ---------- Subcommand: ancestor-check ----------
# Fetches the promotion base and verifies origin/<base> is an ancestor of HEAD.
# Uses PROJECT_PATH for git operations when set.

cmd_ancestor_check() {
  local base=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --base)
        [ $# -ge 2 ] || _die_usage "--base requires a branch name"
        base="$2"; shift 2 ;;
      *) _die_usage "ancestor-check: unknown flag: $1" ;;
    esac
  done
  [ -n "$base" ] || _die_usage "ancestor-check: --base <branch> is required"

  # The value reaches git as an argument, so an option-shaped or malformed name
  # must never get that far.
  case "$base" in
    -*) _die "invalid base branch name: $base" ;;
  esac
  git check-ref-format "refs/heads/$base" || _die "invalid base branch name: $base"

  local git_dir="${PROJECT_PATH:-.}"
  _require_git_work_tree "$git_dir"

  # Fetch the base into its tracking ref with an explicit refspec, so a narrowed
  # remote.origin.fetch cannot leave that ref stale. Fetch failure fails closed.
  local tracking_ref="refs/remotes/origin/$base"
  if ! git -C "$git_dir" fetch --end-of-options origin "+refs/heads/$base:$tracking_ref" 2>/dev/null; then
    printf '%s: fetch failed for origin/%s — halting (fail closed)\n' "$SCRIPT_NAME" "$base" >&2
    exit 1
  fi

  # The full ref name: a local branch or tag called origin/<base> must not shadow it.
  local base_tip head_sha
  base_tip="$(git -C "$git_dir" rev-parse --verify --quiet "$tracking_ref^{commit}")" || {
    printf '%s: cannot resolve origin/%s\n' "$SCRIPT_NAME" "$base" >&2
    exit 1
  }
  head_sha="$(git -C "$git_dir" rev-parse HEAD)"

  if git -C "$git_dir" merge-base --is-ancestor "$base_tip" "$head_sha" 2>/dev/null; then
    exit 0
  else
    printf '%s: drift detected — origin/%s tip %s is not an ancestor of HEAD %s\n' \
      "$SCRIPT_NAME" "$base" "$base_tip" "$head_sha" >&2
    printf '%s: rebase or merge the base branch and re-review before pushing\n' \
      "$SCRIPT_NAME" >&2
    exit 1
  fi
}

# ---------- Subcommand: assert-reviewed-head ----------
# Verifies the working tree is clean and each of the six Review Gate rows is
# bound to HEAD. Anything that cannot be shown to be bound is refused: a missing
# section, a missing, duplicated, unknown or unparseable row, or a SHA cell that
# is not a commit hash.

cmd_assert_reviewed_head() {
  local story_file=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --story)
        [ $# -ge 2 ] || _die_usage "assert-reviewed-head: --story requires a file path"
        story_file="$2"; shift 2 ;;
      *) _die_usage "assert-reviewed-head: unknown flag: $1" ;;
    esac
  done
  [ -n "$story_file" ] || _die_usage "assert-reviewed-head: --story <file> is required"
  [ -f "$story_file" ] || _die "story file not found: $story_file"

  local git_dir="${PROJECT_PATH:-.}"
  _require_git_work_tree "$git_dir"

  # Clean tree check.
  local dirty
  dirty="$(git -C "$git_dir" status --porcelain 2>/dev/null)" || _die "cannot read working tree state in $git_dir"
  if [ -n "$dirty" ]; then
    printf '%s: working tree is not clean:\n%s\n' "$SCRIPT_NAME" "$dirty" >&2
    exit 1
  fi

  local head_sha head_short
  head_sha="$(git -C "$git_dir" rev-parse --verify --quiet HEAD)" || _die "cannot resolve HEAD in $git_dir"
  head_short="$(git -C "$git_dir" rev-parse --short HEAD)"

  local rows
  rows="$(parse_review_gate_table "$story_file")" || _die "no readable Review Gate table in $story_file"

  local gate row_shas row_sha
  for gate in "${CANONICAL_GATES[@]}"; do
    row_shas="$(printf '%s\n' "$rows" | awk -F'\t' -v g="$gate" '$1 == g { print $4 }')"
    case "$row_shas" in
      "") _die "Review Gate has no row for \"$gate\"" ;;
      *$'\n'*) _die "Review Gate has more than one row for \"$gate\"" ;;
    esac
    row_sha="$row_shas"

    case "$row_sha" in
      absent|none|"—") _die "row \"$gate\" has no reviewed SHA bound" ;;
      *[!0-9a-f]*) _die "row \"$gate\" holds '$row_sha', which is not a commit SHA" ;;
    esac
    if [ "${#row_sha}" -lt 7 ] || [ "${#row_sha}" -gt 40 ]; then
      _die "row \"$gate\" holds '$row_sha', which is not a commit SHA"
    fi

    # A full or abbreviated hash is bound to HEAD when HEAD starts with it.
    case "$head_sha" in
      "$row_sha"*) ;;
      *) _die "row \"$gate\" is bound to $row_sha but HEAD is $head_short" ;;
    esac
  done

  # Every canonical gate matched exactly once, so any further row is unknown.
  local unknown
  unknown="$(printf '%s\n' "$rows" | awk -F'\t' 'NR > 6 { print $1; exit }')"
  [ -z "$unknown" ] || _die "Review Gate has an unknown row \"$unknown\" (expected the six canonical rows)"

  exit 0
}

# ---------- Subcommand: check-layout ----------
# Pre-push review needs a story worktree whose tree the review artifacts do not
# dirty. Refuses worktree mode off, a code path that is not a linked worktree,
# and a story file inside the code work tree. A non-git code path skips (exit 3)
# and a project with no promotion chain passes, since neither ever pushes.

_layout_refusal() {
  printf '%s: review_before_merge cannot run in this layout: %s\n' "$SCRIPT_NAME" "$1" >&2
  printf '%s: enable worktree mode with GAIA_WORKTREE_MODE=1, or set dev_story.review_before_merge to false\n' "$SCRIPT_NAME" >&2
  exit 1
}

# Print the absolute physical path of a file, following symlinks.
_real_file_path() {
  local path="$1" dir link
  while [ -L "$path" ]; do
    link="$(readlink "$path")"
    case "$link" in
      /*) path="$link" ;;
      *) path="$(dirname "$path")/$link" ;;
    esac
  done
  dir="$(cd "$(dirname "$path")" 2>/dev/null && pwd -P)" || return 1
  printf '%s/%s\n' "$dir" "$(basename "$path")"
}

# Prints the promotion chain's first branch, nothing when there is none or the
# code path is not a git work tree. Non-zero when the guard itself failed.
_promotion_base() {
  local code_path="$1" cfg out rc=0
  cfg="$(_discover_shared_config)"
  out="$(cd "$code_path" && PROJECT_CONFIG="${cfg:-${PROJECT_CONFIG:-}}" \
    "$SCRIPT_DIR/promotion-chain-guard.sh" 2>&1)" || rc=$?
  case "$rc" in
    0)
      # No PRESENT line on a clean exit is the guard's non-git skip.
      printf '%s\n' "$out" | sed -n 's/^PRESENT://p'
      ;;
    1)
      case "$out" in
        *"ABSENT:"*) ;;
        *) return 1 ;;
      esac
      ;;
    *) return 1 ;;
  esac
}

cmd_check_layout() {
  local story_file="" mode_only=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --story)
        [ $# -ge 2 ] || _die_usage "check-layout: --story requires a file path"
        story_file="$2"; shift 2 ;;
      --worktree-mode-only) mode_only=1; shift ;;
      *) _die_usage "check-layout: unknown flag: $1" ;;
    esac
  done
  if [ "$mode_only" -eq 0 ] && [ -z "$story_file" ]; then
    _die_usage "check-layout: --story <file> or --worktree-mode-only is required"
  fi

  # Resolve the code path. When PROJECT_PATH is unset and the doctor calls
  # --worktree-mode-only from a non-git root, fall back to the config's
  # project_path so the worktree-mode check can still fire.
  local git_dir="${PROJECT_PATH:-.}" base
  if [ "$mode_only" -eq 1 ] && [ -z "${PROJECT_PATH:-}" ]; then
    local _cfg_pairs _cfg_path _cfg_root
    _cfg_pairs="$(_resolve 2>/dev/null)" || true
    _cfg_path="$(printf '%s\n' "$_cfg_pairs" | sed -n "s/^project_path='\\(.*\\)'\$/\\1/p")"
    _cfg_root="$(printf '%s\n' "$_cfg_pairs" | sed -n "s/^project_root='\\(.*\\)'\$/\\1/p")"
    # When the full resolver fails (malformed config), read the code path
    # directly from the shared config file so the worktree-mode check can
    # still fire from a non-git project root.
    if [ -z "$_cfg_path" ]; then
      local _raw_cfg
      _raw_cfg="$(_discover_shared_config)" || true
      if [ -n "$_raw_cfg" ] && [ -f "$_raw_cfg" ]; then
        _cfg_path="$(awk '/^project_path:/ { sub(/^project_path:[[:space:]]*/, ""); gsub(/["'"'"']/, ""); sub(/[[:space:]]*#.*/, ""); print; exit }' "$_raw_cfg" 2>/dev/null)" || true
        _cfg_root="$(awk '/^project_root:/ { sub(/^project_root:[[:space:]]*/, ""); gsub(/["'"'"']/, ""); sub(/[[:space:]]*#.*/, ""); print; exit }' "$_raw_cfg" 2>/dev/null)" || true
        # Resolve relative config root against the config file's directory.
        if [ -n "$_cfg_root" ]; then
          case "$_cfg_root" in
            /*) ;;
            .) _cfg_root="$(cd "$(dirname "$(dirname "$(dirname "$_raw_cfg")")")" 2>/dev/null && pwd -P)" || true ;;
            *) _cfg_root="$(cd "$(dirname "$(dirname "$(dirname "$_raw_cfg")")")/$_cfg_root" 2>/dev/null && pwd -P)" || true ;;
          esac
        else
          # Default root: two levels above .gaia/config/project-config.yaml
          _cfg_root="$(cd "$(dirname "$(dirname "$(dirname "$_raw_cfg")")")" 2>/dev/null && pwd -P)" || true
        fi
      fi
    fi
    if [ -n "$_cfg_path" ]; then
      case "$_cfg_path" in
        /*) git_dir="$_cfg_path" ;;
        *)  git_dir="${_cfg_root:-.}/$_cfg_path" ;;
      esac
    fi
  fi
  _require_git_work_tree "$git_dir"
  base="$(_promotion_base "$git_dir")" || _die "cannot read the promotion chain from $git_dir"
  [ -n "$base" ] || exit 0

  [ "${GAIA_WORKTREE_MODE:-0}" = "1" ] || _layout_refusal "worktree mode is off"
  [ "$mode_only" -eq 0 ] || exit 0

  [ -f "$story_file" ] || _die "story file not found: $story_file"

  local dirs abs_git abs_common toplevel story_real rest
  dirs="$(cd "$git_dir" && git rev-parse --git-dir --git-common-dir --show-toplevel)" \
    || _die "cannot read the git layout of $git_dir"
  abs_git="$(cd "$git_dir" && cd "${dirs%%$'\n'*}" && pwd -P)" || _die "cannot resolve the git directory of $git_dir"
  rest="${dirs#*$'\n'}"
  abs_common="$(cd "$git_dir" && cd "${rest%%$'\n'*}" && pwd -P)" || _die "cannot resolve the common git directory of $git_dir"
  toplevel="$(cd "${rest#*$'\n'}" && pwd -P)" || _die "cannot resolve the work tree of $git_dir"

  [ "$abs_git" != "$abs_common" ] || _layout_refusal "the code path $toplevel is not a linked worktree"

  story_real="$(_real_file_path "$story_file")" || _die "cannot resolve story file: $story_file"
  case "$story_real" in
    "$toplevel"/*) _layout_refusal "the story file $story_real is inside the code work tree $toplevel" ;;
  esac
  exit 0
}

# ---------- Subcommand: find-worktree ----------
# Prints this story's worktree: the newest checkpoint for this story_key whose
# worktree still exists on the story's branch, else a linked worktree on that
# branch. Exit 1 when there is none, naming the key.

_validate_story_key() {
  case "$1" in
    ""|-*|*[!A-Za-z0-9_-]*) _die "invalid story key: $1" ;;
  esac
}

# The one rule that decides whether a branch belongs to a story. The branch is
# <prefix>/<key>-<anything> or <prefix>/<key>, where <prefix> is one of the
# story branch types below and the key may be in any letter case. A key with
# one more or one less trailing digit never matches, because the key must be
# followed by "-" or the end of the name.
STORY_BRANCH_PREFIXES="feat feature fix hotfix bugfix"

_lower() { printf '%s' "$1" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz'; }

_story_branch_matches() {
  local key="$1" branch="$2" prefix rest lkey
  [ -n "$key" ] && [ -n "$branch" ] || return 1
  prefix="${branch%%/*}"
  [ "$prefix" != "$branch" ] || return 1
  case " $STORY_BRANCH_PREFIXES " in
    *" $prefix "*) ;;
    *) return 1 ;;
  esac
  rest="$(_lower "${branch#*/}")"
  lkey="$(_lower "$key")"
  case "$rest" in
    "$lkey"|"$lkey"-*) return 0 ;;
  esac
  return 1
}

_on_story_branch() {
  local dir="$1" key="$2" branch
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  branch="$(git -C "$dir" branch --show-current 2>/dev/null)" || return 1
  _story_branch_matches "$key" "$branch"
}

_worktree_from_checkpoints() {
  local key="$1" root files file path
  root="${CHECKPOINT_ROOT:-${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/memory/checkpoints}"
  [ -d "$root/gaia-dev-story" ] || return 1
  command -v jq >/dev/null 2>&1 || return 1
  files="$(find "$root/gaia-dev-story" -maxdepth 1 -name '*-step-*.json' -exec grep -lF -- "$key" {} + 2>/dev/null | sort -r)" || true
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    path="$(CHECKPOINT_ROOT="$root" "$PLUGIN_ROOT/scripts/resume-checkpoint.sh" read --path "$file" 2>/dev/null \
      | jq -r --arg k "$key" 'select(.key_variables.story_key == $k) | .key_variables.worktree_path // empty' 2>/dev/null)" || continue
    if _on_story_branch "$path" "$key"; then
      printf '%s\n' "$path"
      return 0
    fi
  done <<EOF
$files
EOF
  return 1
}

_worktree_from_git() {
  local key="$1" line path="" first=1
  while IFS= read -r line; do
    case "$line" in
      "worktree "*)
        path=""
        # The first record is the main checkout, never a story worktree.
        [ "$first" -eq 1 ] || path="${line#worktree }"
        first=0
        ;;
      "branch refs/heads/"*)
        if [ -n "$path" ] && _story_branch_matches "$key" "${line#branch refs/heads/}" \
          && _on_story_branch "$path" "$key"; then
          printf '%s\n' "$path"
          return 0
        fi
        ;;
    esac
  done <<EOF
$(git -C "${PROJECT_PATH:-.}" worktree list --porcelain 2>/dev/null)
EOF
  return 1
}

_worktree_from_config_path() {
  # Fallback: when PROJECT_PATH is unset (e.g. running from a non-git root),
  # resolve the code path from config and try git worktree list there.
  local key="$1"
  [ -z "${PROJECT_PATH:-}" ] || return 1
  local _cfg_pairs _cfg_path _cfg_root _resolved
  _cfg_pairs="$(_resolve 2>/dev/null)" || return 1
  _cfg_path="$(printf '%s\n' "$_cfg_pairs" | sed -n "s/^project_path='\\(.*\\)'\$/\\1/p")"
  _cfg_root="$(printf '%s\n' "$_cfg_pairs" | sed -n "s/^project_root='\\(.*\\)'\$/\\1/p")"
  [ -n "$_cfg_path" ] || return 1
  case "$_cfg_path" in
    /*) _resolved="$_cfg_path" ;;
    *)  _resolved="${_cfg_root:-.}/$_cfg_path" ;;
  esac
  [ -d "$_resolved" ] || return 1
  PROJECT_PATH="$_resolved" _worktree_from_git "$key"
}

cmd_find_worktree() {
  local key=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --story-key)
        [ $# -ge 2 ] || _die_usage "find-worktree: --story-key requires a value"
        key="$2"; shift 2 ;;
      *) _die_usage "find-worktree: unknown flag: $1" ;;
    esac
  done
  [ -n "$key" ] || _die_usage "find-worktree: --story-key <key> is required"
  _validate_story_key "$key"
  _worktree_from_checkpoints "$key" || _worktree_from_git "$key" \
    || _worktree_from_config_path "$key" \
    || _die "no worktree on a branch of story $key (feat/, fix/ or another story branch type, then the key and '-')"
}

# ---------- Subcommand: branch-matches ----------
# Exit 0 when the branch belongs to the story, 1 (naming both) when not.

cmd_branch_matches() {
  local key="" branch="" have_branch=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --story-key)
        [ $# -ge 2 ] || _die_usage "branch-matches: --story-key requires a value"
        key="$2"; shift 2 ;;
      --branch)
        [ $# -ge 2 ] || _die_usage "branch-matches: --branch requires a value"
        branch="$2"; have_branch=1; shift 2 ;;
      *) _die_usage "branch-matches: unknown flag: $1" ;;
    esac
  done
  [ -n "$key" ] || _die_usage "branch-matches: --story-key <key> is required"
  [ "$have_branch" -eq 1 ] || _die_usage "branch-matches: --branch <name> is required"
  _validate_story_key "$key"
  _story_branch_matches "$key" "$branch" \
    || _die "branch '$branch' is not a branch of story $key"
}

# ---------- Merged-story checkouts ----------
# A merged story has no worktree left. Its reviews read a detached, unchanged
# checkout of one commit on the integration branch (the first promotion-chain
# branch), at <project-root>/.gaia-worktrees/<key>-commit-<first 12 of sha>.

_project_root_for_checkout() {
  local root="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-}}" pairs
  if [ -z "$root" ]; then
    pairs="$(_resolve 2>/dev/null)" || pairs=""
    root="$(printf '%s\n' "$pairs" | sed -n "s/^project_root='\\(.*\\)'\$/\\1/p")"
  fi
  [ -n "$root" ] && [ -d "$root/.gaia/config" ] || return 1
  (cd "$root" && pwd -P)
}

_code_path_for_checkout() {
  local root="$1" pairs code
  if [ -n "${PROJECT_PATH:-}" ]; then
    code="$PROJECT_PATH"
  else
    pairs="$(_resolve 2>/dev/null)" || pairs=""
    code="$(printf '%s\n' "$pairs" | sed -n "s/^project_path='\\(.*\\)'\$/\\1/p")"
    case "$code" in
      "") return 1 ;;
      /*) ;;
      *) code="$root/$code" ;;
    esac
  fi
  [ -d "$code" ] || return 1
  git -C "$code" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
  printf '%s\n' "$code"
}

# Exit 0 when <sha> is reachable from the integration branch, known locally as
# origin/<base> or <base>. Nothing is fetched.
_on_integration_branch() {
  local repo="$1" sha="$2" root="$3" base ref
  base="$(PROJECT_ROOT="$root" _promotion_base "$repo")" \
    || _die "the integration branch could not be read from the promotion chain"
  [ -n "$base" ] || _die "no integration branch is configured (ci_cd.promotion_chain); a merged commit cannot be checked"
  INTEGRATION_BRANCH="$base"
  for ref in "refs/remotes/origin/$base" "refs/heads/$base"; do
    git -C "$repo" show-ref --verify --quiet "$ref" || continue
    git -C "$repo" merge-base --is-ancestor "$sha" "$ref" 2>/dev/null && return 0
  done
  return 1
}

# Exit 0 when <path> is a detached, clean checkout whose HEAD is <sha>.
_checkout_unchanged() {
  local path="$1" sha="$2" head changes
  [ -d "$path" ] || return 1
  head="$(git -C "$path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || return 1
  [ "$head" = "$sha" ] || { CHECKOUT_PROBLEM="its HEAD is $head, not $sha"; return 1; }
  if git -C "$path" symbolic-ref -q HEAD >/dev/null 2>&1; then
    CHECKOUT_PROBLEM="it is on a branch, not detached"
    return 1
  fi
  changes="$(git -C "$path" status --porcelain --untracked-files=all 2>/dev/null)" \
    || { CHECKOUT_PROBLEM="its status cannot be read"; return 1; }
  [ -z "$changes" ] || { CHECKOUT_PROBLEM="it has changed, new or deleted files:"$'\n'"$changes"; return 1; }
  return 0
}

# ---------- Temporary copy of a story worktree's last commit ----------
# The one way to check out a commit that is not on the integration branch. The
# copy never outlives this process: it is made next to the story worktree under
# a name of its own, one command runs with its path, and it is removed after a
# pass, a failure or an interrupt. Only the path made here is ever removed. A
# kill that cannot be caught (KILL, power loss) leaves the copy behind.

COPY_PATH=""    # set only once this process has created the directory
COPY_REPO=""
COPY_CHILD=""
COPY_SIGNAL=0

# Print the process ids below <pid>, one per line.
_copy_descendants() {
  ps -A -o pid= -o ppid= 2>/dev/null | awk -v top="$1" '
    { parent[$1] = $2 }
    END {
      in_tree[top] = 1
      do {
        grew = 0
        for (p in parent) if (!(p in in_tree) && (parent[p] in in_tree)) { in_tree[p] = 1; grew = 1 }
      } while (grew)
      for (p in in_tree) if (p != top) print p
    }'
}

# End the command and everything it started. Its test runner puts the tests in
# a process group of their own, so signalling the command alone is not enough.
_copy_stop_child() {
  local pids p alive n=0
  [ -n "$COPY_CHILD" ] || return 0
  pids="$COPY_CHILD $(_copy_descendants "$COPY_CHILD" | tr '\n' ' ')"
  for p in $pids; do kill -TERM "$p" 2>/dev/null || true; done
  while [ "$n" -lt 50 ]; do
    alive=""
    for p in $pids; do kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
    [ -n "$alive" ] || break
    sleep 0.1
    n=$((n + 1))
  done
  for p in $alive; do kill -KILL "$p" 2>/dev/null || true; done
  wait "$COPY_CHILD" 2>/dev/null || true
  COPY_CHILD=""
}

_copy_on_signal() {
  [ "$COPY_SIGNAL" -ne 0 ] || COPY_SIGNAL="$1"
  _copy_stop_child
}

# Remove the copy. Forced, because the command may have left files in it.
_copy_remove() {
  local path="$COPY_PATH"
  trap '' INT TERM HUP
  _copy_stop_child
  [ -n "$path" ] || return 0
  COPY_PATH=""
  if ! git -C "$COPY_REPO" worktree remove --force "$path" >/dev/null 2>&1; then
    rm -rf -- "${path:?}" 2>/dev/null || true
    # Drops git's record of this one path; fails harmlessly when there is none.
    git -C "$COPY_REPO" worktree remove --force "$path" >/dev/null 2>&1 || true
  fi
  [ ! -e "$path" ] && return 0
  printf '%s: could not remove the temporary copy %s; remove it by hand\n' "$SCRIPT_NAME" "$path" >&2
  return 1
}

_copy_on_exit() {
  local rc=$?
  trap - EXIT
  _copy_remove || rc=4
  [ "$rc" -eq 4 ] || [ "$COPY_SIGNAL" -eq 0 ] || rc=$((128 + COPY_SIGNAL))
  exit "$rc"
}

# _run_in_worktree_copy <story key> <commit> <story worktree> <command> [args]
_run_in_worktree_copy() {
  local key="$1" commit="$2" wt="$3" mode branch full head dirty path rc=0
  shift 3
  mode="$(cmd_mode)" || _die "the review order could not be read; no copy is made"
  [ "$mode" = "pre-push" ] \
    || _die "an unmerged commit is checked out only in the review-before-push order (dev_story.review_before_merge: true); this project uses the $mode order"

  [ -d "$wt" ] || _die "the story worktree does not exist or is not a directory: $wt"
  wt="$(cd "$wt" && pwd -P)"
  { [ "$(git -C "$wt" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] \
    && [ -z "$(git -C "$wt" rev-parse --show-prefix)" ]; } \
    || _die "--from-worktree must be the top directory of the story worktree: $wt"
  [ "$(cd "$wt" && cd "$(git rev-parse --git-dir)" && pwd -P)" != "$(cd "$wt" && cd "$(git rev-parse --git-common-dir)" && pwd -P)" ] \
    || _die "--from-worktree must be a linked worktree, not the main checkout: $wt"
  branch="$(git -C "$wt" symbolic-ref -q --short HEAD 2>/dev/null)" || branch=""
  _story_branch_matches "$key" "$branch" \
    || _die "the worktree $wt is on '${branch:-no branch}', which is not a branch of story $key"

  head="$(git -C "$wt" rev-parse --verify --quiet 'HEAD^{commit}')" || _die "cannot read the last commit of $wt"
  full="$(git -C "$wt" rev-parse --verify --quiet "${commit}^{commit}" 2>/dev/null)" \
    || _die "commit $commit is not in the repository of $wt"
  [ "$full" = "$head" ] || _die "asked for commit $full, but the last commit of $wt is $head"
  dirty="$(git -C "$wt" status --porcelain --untracked-files=all 2>/dev/null)" || _die "cannot read the state of $wt"
  [ -z "$dirty" ] || _die "the story worktree $wt has files that are not committed, so its last commit is not what you see there. Commit or remove them, then run again:"$'\n'"$dirty"

  # From here on a signal ends the command, if it runs, and is noted; the copy
  # is removed on the way out.
  COPY_REPO="$wt"
  trap _copy_on_exit EXIT
  trap '_copy_on_signal 2' INT
  trap '_copy_on_signal 15' TERM
  trap '_copy_on_signal 1' HUP

  # mkdir fails on anything that exists, so the path is certainly this run's.
  path="$(dirname "$wt")/$key-copy-$(printf '%s' "$full" | cut -c1-12)-$$"
  mkdir "$path" 2>/dev/null || _die "cannot create the temporary copy $path"
  COPY_PATH="$path"
  git -C "$wt" worktree add --detach "$path" "$full" >/dev/null 2>&1 \
    || _die "cannot check out $full at $path"
  [ "$COPY_SIGNAL" -eq 0 ] || exit 1

  # In the background, so that an interrupt is handled at once. Job control
  # keeps INT working in the command; a plain background job would ignore it.
  set -m
  "$@" "$path" </dev/null &
  COPY_CHILD=$!
  set +m
  # A signal that came before COPY_CHILD was set found no command to end.
  [ "$COPY_SIGNAL" -eq 0 ] || exit 1
  wait "$COPY_CHILD" || rc=$?
  [ "$COPY_SIGNAL" -eq 0 ] || exit 1
  COPY_CHILD=""
  exit "$rc"
}

# ---------- Subcommand: commit-checkout ----------
# Prints the checkout of a merged story's commit, making it when absent.
# With --remove, removes it (never forced); a changed checkout is kept.
# With --from-worktree, runs one command in a temporary copy (see above).

cmd_commit_checkout() {
  local key="" commit="" remove=0 from_wt="" run_command=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --story-key)
        [ $# -ge 2 ] || _die_usage "commit-checkout: --story-key requires a value"
        key="$2"; shift 2 ;;
      --commit)
        [ $# -ge 2 ] || _die_usage "commit-checkout: --commit requires a value"
        commit="$2"; shift 2 ;;
      --remove) remove=1; shift ;;
      --from-worktree)
        { [ $# -ge 2 ] && [ -n "$2" ]; } || _die_usage "commit-checkout: --from-worktree requires a value"
        from_wt="$2"; shift 2 ;;
      --) run_command=1; shift; break ;;
      *) _die_usage "commit-checkout: unknown flag: $1" ;;
    esac
  done
  [ -n "$key" ] || _die_usage "commit-checkout: --story-key <key> is required"
  [ -n "$commit" ] || _die_usage "commit-checkout: --commit <sha> is required"
  _validate_story_key "$key"
  case "$commit" in
    *[!0-9a-fA-F]*) _die "invalid commit: $commit (give a hexadecimal commit id)" ;;
  esac
  [ "${#commit}" -ge 7 ] && [ "${#commit}" -le 40 ] || _die "invalid commit: $commit (7 to 40 hexadecimal digits)"
  if [ -n "$from_wt" ] || [ "$run_command" -eq 1 ]; then
    [ -n "$from_wt" ] || _die_usage "commit-checkout: a command needs --from-worktree"
    [ "$remove" -eq 0 ] || _die_usage "commit-checkout: --remove does not go with --from-worktree; the copy is removed by itself"
    [ "$run_command" -eq 1 ] && [ $# -gt 0 ] || _die_usage "commit-checkout: --from-worktree needs -- <command>"
    _run_in_worktree_copy "$key" "$commit" "$from_wt" "$@"
  fi

  local root code full path
  root="$(_project_root_for_checkout)" || _die "cannot find the project root (a directory holding .gaia/config); set PROJECT_ROOT"
  code="$(_code_path_for_checkout "$root")" || _die "cannot find the code repository; set PROJECT_PATH"
  full="$(git -C "$code" rev-parse --verify --quiet "${commit}^{commit}" 2>/dev/null)" \
    || _die "commit $commit is not in the code repository $code"
  path="$root/.gaia-worktrees/$key-commit-$(printf '%s' "$full" | cut -c1-12)"

  CHECKOUT_PROBLEM=""
  if [ "$remove" -eq 1 ]; then
    [ -e "$path" ] || exit 0
    _checkout_unchanged "$path" "$full" \
      || _die "kept the checkout $path: $CHECKOUT_PROBLEM"
    git -C "$code" worktree remove "$path" >/dev/null 2>&1 \
      || _die "cannot remove the checkout $path"
    exit 0
  fi

  INTEGRATION_BRANCH=""
  _on_integration_branch "$code" "$full" "$root" \
    || _die "commit $full is not on the integration branch $INTEGRATION_BRANCH; nothing is recorded"

  if [ -e "$path" ]; then
    _checkout_unchanged "$path" "$full" \
      || _die "the checkout $path cannot be used: $CHECKOUT_PROBLEM"
  else
    mkdir -p "$root/.gaia-worktrees" || _die "cannot create $root/.gaia-worktrees"
    git -C "$code" worktree add --detach "$path" "$full" >/dev/null 2>&1 \
      || _die "cannot check out $full at $path"
  fi
  printf '%s\n' "$path"
}

# ---------- Subcommand: check-worktree ----------
# Exit 0 when <path> may be reviewed for the story: a work tree on a branch of
# the story, or the story's unchanged checkout of a commit on the integration
# branch (as commit-checkout makes it). Anything else exits 1 naming the path.

cmd_check_worktree() {
  local key="" path=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --story-key)
        [ $# -ge 2 ] || _die_usage "check-worktree: --story-key requires a value"
        key="$2"; shift 2 ;;
      --path)
        [ $# -ge 2 ] || _die_usage "check-worktree: --path requires a value"
        path="$2"; shift 2 ;;
      *) _die_usage "check-worktree: unknown flag: $1" ;;
    esac
  done
  [ -n "$key" ] || _die_usage "check-worktree: --story-key <key> is required"
  [ -n "$path" ] || _die_usage "check-worktree: --path <dir> is required"
  _validate_story_key "$key"
  [ -d "$path" ] || _die "worktree path does not exist or is not a directory: $path"
  git -C "$path" rev-parse --is-inside-work-tree >/dev/null 2>&1 \
    || _die "worktree path is not a git work tree: $path"

  local branch
  branch="$(git -C "$path" symbolic-ref -q --short HEAD 2>/dev/null)" || branch=""
  if [ -n "$branch" ]; then
    _story_branch_matches "$key" "$branch" \
      || _die "worktree branch '$branch' is not a branch of story $key"
    exit 0
  fi

  # Detached: only the story's own commit checkout is accepted.
  local abs top head parent root
  abs="$(cd "$path" && pwd -P)" || _die "cannot resolve $path"
  top="$(cd "$(git -C "$abs" rev-parse --show-toplevel)" && pwd -P)" || _die "cannot resolve the work tree of $path"
  head="$(git -C "$top" rev-parse --verify --quiet 'HEAD^{commit}')" || _die "cannot read the HEAD of $path"
  parent="$(dirname "$top")"
  root="$(dirname "$parent")"
  [ "$(basename "$parent")" = ".gaia-worktrees" ] && [ -d "$root/.gaia/config" ] \
    && [ "$(basename "$top")" = "$key-commit-$(printf '%s' "$head" | cut -c1-12)" ] \
    || _die "worktree $path is detached and is not the checkout of a merged commit of story $key"
  CHECKOUT_PROBLEM=""
  _checkout_unchanged "$top" "$head" || _die "the checkout $path cannot be used: $CHECKOUT_PROBLEM"
  INTEGRATION_BRANCH=""
  _on_integration_branch "$top" "$head" "$root" \
    || _die "commit $head is not on the integration branch $INTEGRATION_BRANCH; nothing is recorded"
  exit 0
}

# ---------- Subcommand: merge-guard ----------
# Decides review -> done for a pre-push story; every caller that can make that
# move shares this one decision. Default mode ends right after the mode read,
# with no verifier or network call. Anything that cannot be determined refuses.

_merge_refusal() {
  printf '%s: review -> done refused for %s: %s\n' "$SCRIPT_NAME" "$1" "$2" >&2
  exit 1
}

cmd_merge_guard() {
  local key=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --story-key)
        [ $# -ge 2 ] || _die_usage "merge-guard: --story-key requires a value"
        key="$2"; shift 2 ;;
      *) _die_usage "merge-guard: unknown flag: $1" ;;
    esac
  done
  [ -n "$key" ] || _die_usage "merge-guard: --story-key <key> is required"

  [ "${GAIA_ALLOW_REVIEW_TO_DONE_WITHOUT_GATE:-0}" != "1" ] || exit 0

  local mode
  mode="$(cmd_mode 2>/dev/null)" || mode=""
  if [ "$mode" = "pre-push" ]; then
    : # Guard engages below.
  elif [ -n "$mode" ]; then
    # Mode resolved to something other than pre-push (e.g. "default").
    exit 0
  else
    # Mode could not be resolved (resolver failure). Check whether the key
    # is set to true directly from config, bypassing the resolver.
    # Any YAML boolean true spelling -> refuse: the user opted in.
    # Key absent or false -> allow: the user never opted in.
    # Key unreadable -> refuse: the opt-in cannot be ruled out.
    local raw_val
    if raw_val="$(_raw_key_from_config)"; then
      case "$raw_val" in
        # Every YAML 1.1 boolean true spelling (the set yq and common loaders
        # accept). Quoted forms ("true", 'true') are stripped by _awk_raw_key.
        true|True|TRUE|yes|Yes|YES|on|On|ON|y|Y)
          _merge_refusal "$key" \
            "the project has opted in to pre-push review but the config resolver failed; fix the config or set the key to false"
          ;;
        ""|false|False|FALSE|no|No|NO|off|Off|OFF|n|N)
          # Key absent, false, or a YAML false synonym — the user never
          # opted in. Allow.
          exit 0
          ;;
        *)
          # Ambiguous value — cannot rule out an opt-in. Fail closed.
          _merge_refusal "$key" \
            "dev_story.review_before_merge has an ambiguous value '$raw_val'; the opt-in cannot be ruled out (resolver failed)"
          ;;
      esac
    else
      # Config file cannot be found or parsed — cannot rule out an opt-in.
      _merge_refusal "$key" \
        "the config file could not be read to check the review ordering opt-in"
    fi
  fi

  # Validate after the mode check so default-mode users with non-standard keys
  # are never refused (they exit 0 above and no verifier or network call runs).
  _validate_story_key "$key"

  # The code path comes from config: a transition may run from a non-git root.
  local pairs code_path root
  pairs="$(_resolve 2>/dev/null)" || _merge_refusal "$key" "the code path could not be read from project config"
  code_path="$(printf '%s\n' "$pairs" | sed -n "s/^project_path='\\(.*\\)'\$/\\1/p")"
  root="$(printf '%s\n' "$pairs" | sed -n "s/^project_root='\\(.*\\)'\$/\\1/p")"
  [ -n "$code_path" ] || _merge_refusal "$key" "project config names no code path"
  case "$code_path" in
    /*) ;;
    *) code_path="$root/$code_path" ;;
  esac
  [ -d "$code_path" ] || _merge_refusal "$key" "the code path does not exist: $code_path"

  local base target rc=0
  base="$(_promotion_base "$code_path")" || _merge_refusal "$key" "the promotion chain could not be read"
  target="${base:---no-chain}"
  PROJECT_PATH="$code_path" "$SCRIPT_DIR/verify-pr-merged.sh" --strict "$key" "$target" >/dev/null 2>&1 || rc=$?
  case "$rc" in
    0|3) exit 0 ;;
    2) _merge_refusal "$key" "its PR is not verified merged; finish push and merge with /gaia-dev-story $key" ;;
    *) _merge_refusal "$key" "the merge could not be verified (exit $rc); finish push and merge with /gaia-dev-story $key" ;;
  esac
}

# ---------- Dispatch ----------

[ $# -ge 1 ] || _die_usage "subcommand required"

subcmd="$1"; shift
case "$subcmd" in
  mode)                 cmd_mode "$@" ;;
  ancestor-check)       cmd_ancestor_check "$@" ;;
  assert-reviewed-head) cmd_assert_reviewed_head "$@" ;;
  check-layout)         cmd_check_layout "$@" ;;
  find-worktree)        cmd_find_worktree "$@" ;;
  branch-matches)       cmd_branch_matches "$@" ;;
  check-worktree)       cmd_check_worktree "$@" ;;
  commit-checkout)      cmd_commit_checkout "$@" ;;
  merge-guard)          cmd_merge_guard "$@" ;;
  --help|-h)
    printf 'Usage: %s {mode|ancestor-check|assert-reviewed-head|check-layout|find-worktree|branch-matches|check-worktree|commit-checkout|merge-guard} [options]\n' "$SCRIPT_NAME"
    exit 0 ;;
  *) _die_usage "unknown subcommand: $subcmd" ;;
esac
