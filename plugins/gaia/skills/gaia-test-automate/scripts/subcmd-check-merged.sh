#!/usr/bin/env bash
# subcmd-check-merged.sh — /gaia-test-automate --check-merged subcommand, and the
# check that --check-worktree runs in a temporary copy of a story worktree.
#
# Read-only check of one commit of a story, merged or not: runs the test files the story's
# File List names against a pinned checkout, and writes execution evidence and a
# report that both name the checkout's full head commit. It generates and edits
# no test, never changes the checkout, and never writes the Review Gate row.
#
# Usage:
#   subcmd-check-merged.sh <story_key> --commit <sha> --code-tree <dir>
#                          [--story-file <path>] [--config <yaml>]
#                          [--out-dir <dir>] [--run-id <id>] [--round <N>]
#                          [--from-worktree <dir>]
#
#   --commit      The commit to check. The checkout's HEAD must be it.
#   --code-tree   Top directory of a clean git checkout of that commit.
#   --story-file  Default: resolved from the story key.
#   --config      Default: project-config.yaml in the project's config directory.
#   --out-dir     Must be outside the checkout. Default:
#                 <state dir>/review/test-automate/<story_key>
#   --run-id      Review run this check belongs to; named in the report.
#   --round       Number of the review round. From round 2 on the report gets a
#                 -pass<N> suffix, so the reports of earlier rounds are kept.
#   --from-worktree  The story worktree the checkout is a temporary copy of.
#                 Only named in the report; every check stays the same.
#
# Output, named per story and per commit:
#   <out-dir>/<story_key>-<sha>-check-merged-evidence.json   (the latest run)
#   <out-dir>/<story_key>-<sha>-check-merged-report[-pass<N>].md
#
# The report names the time and process of its run, so checking the same commit
# again gives a new report and not a copy of the earlier one.
#
# Exit codes:
#   0  The listed tests ran and passed; the evidence can back a PASSED
#   1  Refused before anything ran; nothing was written
#   2  The listed tests ran and at least one failed; the evidence records it
#   3  No evidence that can back a PASSED: nothing to run, no test executed, the
#      time limit reached without a failed test, or the run changed the checkout.
#      The report gives the reason.
#
# POSIX discipline: bash 3.2 compatible.

set -euo pipefail
LC_ALL=C; export LC_ALL

SCRIPT_NAME="subcmd-check-merged.sh"
SCRIPT_DIR="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" >/dev/null && pwd)"
PLUGIN_SCRIPTS="$(CDPATH='' cd -- "$SCRIPT_DIR/../../.." >/dev/null && pwd)/scripts"
# Looking at the checkout must not refresh its index file.
GIT_OPTIONAL_LOCKS=0; export GIT_OPTIONAL_LOCKS

# Print stdin with a blank for every control character but tab and line end: test
# names, skip texts and file names of the project must not steer the terminal.
_cm_plain() { LC_ALL=C sed $'s/[\001-\010\013-\037\177]/ /g; s/\302[\200-\237]/ /g'; }

_cm_die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" | _cm_plain >&2; exit 1; }

_cm_usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]:-$0}"; }

# Print a path with its existing part resolved, without creating anything.
_cm_physical() {
  local p="$1" rest=""
  case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
  while [ ! -d "$p" ]; do
    rest="/${p##*/}$rest"
    p="${p%/*}"
    [ -n "$p" ] || p=/
  done
  p="$(cd "$p" && pwd -P)"
  printf '%s%s\n' "${p%/}" "$rest"
}

# Print the state of the checkout: its head, git's view, and every path with the
# content of files and the target of links, ignored files included. The folder
# node_modules/.vite-temp itself is left out: vite leaves it behind, empty, when it
# reads a config file. A file in it still counts.
_cm_snapshot() {
  (
    cd "$CODE_TREE" || exit 1
    printf 'HEAD %s\n' "$(git rev-parse HEAD)"
    git status --porcelain --untracked-files=all | sed 's/^/status /'
    find . -path ./.git -prune -o ! -type f ! -type l ! \( -type d -path '*/node_modules/.vite-temp' \) -print | sed 's/^/path /'
    find . -path ./.git -prune -o -type f -exec cksum {} + | sed 's/^/file /'
    # shellcheck disable=SC2016 # expanded by the inner shell
    find . -path ./.git -prune -o -type l -exec sh -c \
      'for f in "$@"; do printf "link %s -> %s\n" "$f" "$(readlink "$f")"; done' sh {} +
  ) | sort
}

STORY_KEY="" COMMIT="" CODE_TREE="" STORY_FILE="" CONFIG="" OUT_DIR="" RUN_ID="" ROUND=1 FROM_WORKTREE=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) _cm_usage; exit 0 ;;
    --commit|--code-tree|--story-file|--config|--out-dir|--run-id|--round|--from-worktree)
      { [ $# -ge 2 ] && [ -n "$2" ]; } || _cm_die "$1 requires a value"
      case "$1" in
        --commit)     COMMIT="$2" ;;
        --code-tree)  CODE_TREE="$2" ;;
        --story-file) STORY_FILE="$2" ;;
        --config)     CONFIG="$2" ;;
        --out-dir)    OUT_DIR="$2" ;;
        --run-id)     RUN_ID="$2" ;;
        --round)      ROUND="$2" ;;
        --from-worktree) FROM_WORKTREE="$2" ;;
      esac
      shift 2 ;;
    -*) _cm_die "unknown argument: $1" ;;
    *)  [ -z "$STORY_KEY" ] || _cm_die "unexpected argument: $1"
        STORY_KEY="$1"; shift ;;
  esac
done

# ---------- Checks before anything runs or is written ----------
[[ "$STORY_KEY" =~ ^E[0-9]+-S[0-9]+$ ]] || _cm_die "a story key is required (got '$STORY_KEY')"
[ -n "$COMMIT" ] || _cm_die "--commit is required"
[ -n "$CODE_TREE" ] || _cm_die "--code-tree is required"
[[ "$ROUND" =~ ^[1-9][0-9]*$ ]] || _cm_die "--round must be a positive whole number, got '$ROUND'"
[[ "$RUN_ID" =~ ^[A-Za-z0-9._-]*$ ]] || _cm_die "--run-id must be letters, digits, dots, dashes or underscores, got '$RUN_ID'"
command -v jq >/dev/null 2>&1 || _cm_die "jq is required to write the evidence"

[ -d "$CODE_TREE" ] || _cm_die "--code-tree is not a directory: $CODE_TREE"
CODE_TREE="$(cd "$CODE_TREE" && pwd -P)"
{ [ "$(git -C "$CODE_TREE" rev-parse --is-inside-work-tree 2>/dev/null)" = "true" ] \
  && [ -z "$(git -C "$CODE_TREE" rev-parse --show-prefix)" ]; } \
  || _cm_die "--code-tree must be the top directory of a git checkout: $CODE_TREE"
HEAD_SHA="$(git -C "$CODE_TREE" rev-parse --verify 'HEAD^{commit}' 2>/dev/null)" \
  || _cm_die "--code-tree has no commit: $CODE_TREE"

[[ "$COMMIT" =~ ^[0-9a-fA-F]{4,40}$ ]] || _cm_die "--commit must be a hex commit (4 to 40 digits), got '$COMMIT'"
_cm_full="$(git -C "$CODE_TREE" rev-parse --verify "${COMMIT}^{commit}" 2>/dev/null)" \
  || _cm_die "commit $COMMIT is not known in $CODE_TREE, whose HEAD is $HEAD_SHA"
[ "$_cm_full" = "$HEAD_SHA" ] \
  || _cm_die "asked to check commit $_cm_full, but the HEAD of $CODE_TREE is $HEAD_SHA"

_cm_dirty="$(git -C "$CODE_TREE" status --porcelain --untracked-files=all)" \
  || _cm_die "cannot read the state of $CODE_TREE"
[ -z "$_cm_dirty" ] || _cm_die "the code tree differs from commit $HEAD_SHA, so a run would not test that commit:
$_cm_dirty"

if [ -z "$STORY_FILE" ]; then
  STORY_FILE="$("$PLUGIN_SCRIPTS/resolve-story-file.sh" "$STORY_KEY")" \
    || _cm_die "cannot resolve the story file of $STORY_KEY; pass --story-file"
fi
[ -r "$STORY_FILE" ] || _cm_die "story file not readable: $STORY_FILE"
_cm_key="$(awk '
  NR == 1 && /^---/ { fm = 1; next }
  fm && /^---/ { exit }
  fm && /^key:/ { sub(/^key:[[:space:]]*/, ""); gsub(/["\047[:space:]]/, ""); print; exit }
' "$STORY_FILE")"
[ "$_cm_key" = "$STORY_KEY" ] \
  || _cm_die "story file $STORY_FILE belongs to '$_cm_key', not to $STORY_KEY"

if [ -z "$CONFIG" ] || [ -z "$OUT_DIR" ]; then
  # shellcheck source=../../../scripts/lib/gaia-paths.sh
  . "$PLUGIN_SCRIPTS/lib/gaia-paths.sh" || _cm_die "cannot resolve the project paths; pass --config and --out-dir"
  [ -n "$CONFIG" ] || CONFIG="$GAIA_CONFIG_DIR/project-config.yaml"
  [ -n "$OUT_DIR" ] || OUT_DIR="$GAIA_STATE_DIR/review/test-automate/$STORY_KEY"
fi
[ -r "$CONFIG" ] || _cm_die "project config not readable: $CONFIG"
OUT_DIR="$(_cm_physical "$OUT_DIR")"
case "$OUT_DIR/" in
  "$CODE_TREE"/*) _cm_die "the output directory $OUT_DIR is inside the code tree; use a separate checkout or --out-dir" ;;
esac

# ---------- Run ----------
WORK="$(mktemp -d "${TMPDIR:-/tmp}/gaia-check-merged.XXXXXX")"
trap 'rm -rf "${WORK:?}"' EXIT
_cm_snapshot > "$WORK/before" || _cm_die "cannot read every file of $CODE_TREE"

mkdir "$WORK/run"
_cm_rc=0
"$PLUGIN_SCRIPTS/review-common/qa-test-runner.sh" \
  --story-key "$STORY_KEY" --workdir "$WORK/run" --config "$CONFIG" --context local \
  --story-file "$STORY_FILE" --require-story-scope --listed-tests-only \
  --code-tree "$CODE_TREE" || _cm_rc=$?
_cm_ran="$WORK/run/execution-evidence.json"

_cm_changes=""
if _cm_snapshot > "$WORK/after"; then
  _cm_changes="$(diff "$WORK/before" "$WORK/after" | sed -n 's/^< /before: /p; s/^> /after:  /p')" || true
else
  _cm_changes="the code tree could not be read after the run"
fi

# ---------- Decide ----------
RESULT="" REASON=""
_cm_facts="$(jq -r '
  [.suites[] | select(.required != false) | select(has("skip_reason") | not)] as $r
  | [([$r[].pass_count] | add // 0), ([$r[].fail_count] | add // 0),
     ($r | any(.exit_code != 0)), (.skipped // false), (.head_sha // "none"),
     ([$r[] | .exit_code | select(. != 0)] | first // 0),
     ($r | any(.timeout == true or .exit_code > 128))]
  | join(" ")' "$_cm_ran" 2>/dev/null)" || _cm_facts=""
read -r _cm_pass _cm_fail _cm_nonzero _cm_skipped _cm_named _cm_exit _cm_killed \
  <<<"${_cm_facts:-0 0 false true none 0 false}"

# On some hosts bats exits non-zero for a file without tests, and the runner then
# records a failure that no test had. Only a result line shows that a test was
# executed. A run that timed out or was killed stays a failure.
_cm_none_ran=false
if [ "$_cm_nonzero" = "true" ] && [ "$_cm_killed" = "false" ] && [ "$_cm_pass" -eq 0 ]; then
  _cm_log="$WORK/run/qa-tier-output-$HEAD_SHA.log"
  if [ -r "$_cm_log" ] && ! grep -qE '^not ok [0-9]+' "$_cm_log"; then
    _cm_none_ran=true _cm_fail=0
  fi
fi

# With other runners than bats the evidence says per file whether it was part of
# the run. Then only a result line of a test is a failed test: a reached time
# limit or an exit code alone has its own message.
_cm_planned="$(jq -r '[.suites[].files[]? | has("part_of_run")] | any' "$_cm_ran" 2>/dev/null)" || _cm_planned=false
_cm_self_skipped=""
_cm_limit="$(jq -r '[(.diagnostics // [])[] | select(startswith("time limit reached"))] | join("; ")' "$_cm_ran" 2>/dev/null)" || _cm_limit=""
if [ "$_cm_planned" = "true" ]; then
  _cm_none_ran=false
  _cm_fail="$(grep -cE '^not ok [0-9]+' "$WORK/run/qa-tier-output-$HEAD_SHA.log")" || _cm_fail="${_cm_fail:-0}"
  _cm_self_skipped="$(jq -r '[.diagnostics[] | select(startswith("skipped by the run"))] | join("; ")' "$_cm_ran")" \
    || _cm_self_skipped="the evidence cannot be read"
fi

# A file or a suite of which no test was executed must not hide behind another
# one that passed. For .bats files the gate itself asks per file, because a
# record of a macOS run can stand in for them. A Go file without a test of its own
# only has to be compiled into the run.
_cm_idle="$(jq -r '
  (.code_tree // "") as $tree | (.diagnostics // []) as $said
  | [.suites[] | select(.required != false) | select(has("skip_reason") | not)] as $r
  | ([$r[] | .name as $runner | (.files // [])[] | select(.file | endswith(".bats") | not)
      | select((.pass_count + .fail_count == 0 and .helper != true) or .part_of_run == false)
      | (.file | ltrimstr($tree + "/")) as $file
      # Why the output of go was not read stands in the diagnostics.
      | first(($said[] | select(startswith("go: the output of go test for \($file) is larger than")) | ltrimstr("go: ")), null) as $unread
      | " of \($file)"
        + (if $unread != null then " (not part of the run: \($unread))"
           elif .part_of_run == false then " (not part of the run: \($runner) reported no result for it and ended with exit code \(.exit_code))"
           elif (.skip_count // 0) > 0 then " (all its tests were skipped)"
           else " (it holds no test)" end)]
    + (if ([$r[].pass_count] | add // 0) == 0 then [] else
        [$r[] | select(.pass_count + .fail_count == 0) | " in suite \(.name)"] end))
  | join(",")' "$_cm_ran" 2>/dev/null)" || _cm_idle=" that the evidence shows"

if [ -n "$_cm_changes" ]; then
  RESULT="NO EVIDENCE" REASON="the run changed the code tree"
elif [ "$_cm_rc" -ne 0 ] || [ "$_cm_skipped" = "true" ]; then
  RESULT="NO EVIDENCE"
  REASON="$(jq -r '.diagnostics | join("; ")' "$_cm_ran" 2>/dev/null)" || REASON=""
  [ -n "$REASON" ] || REASON="the test runner failed with exit code $_cm_rc"
elif [ "$_cm_named" != "$HEAD_SHA" ]; then
  RESULT="NO EVIDENCE" REASON="the test runner did not name commit $HEAD_SHA in its evidence"
elif [ "$_cm_none_ran" = "true" ]; then
  RESULT="NO EVIDENCE" REASON="no test was executed (the test command ended with exit code $_cm_exit)"
elif [ "$_cm_fail" -gt 0 ] || { [ "$_cm_nonzero" = "true" ] && [ "$_cm_planned" != "true" ] && [ -z "$_cm_limit" ]; }; then
  RESULT="TESTS FAILED" REASON="at least one listed test failed${_cm_limit:+; $_cm_limit}"
  [ "$_cm_planned" != "true" ] || REASON="$REASON; preparing steps of the project's test command are not run by this check: when the test needs them, run them first and check again; the variables that npm sets itself (npm_package_...) are not set"
elif [ -n "$_cm_limit" ]; then
  RESULT="NO EVIDENCE" REASON="$_cm_limit"
elif [ -n "$_cm_self_skipped" ]; then
  RESULT="NO EVIDENCE" REASON="$_cm_self_skipped${_cm_idle:+; no test was executed$_cm_idle}"
elif [ -n "$_cm_idle" ]; then
  RESULT="NO EVIDENCE" REASON="no test was executed$_cm_idle"
elif [ "$_cm_nonzero" = "true" ]; then
  RESULT="NO EVIDENCE"
  REASON="$(jq -r '[.suites[] | select(.exit_code != 0) | "\(.name) ended with exit code \(.exit_code)"] | join(", ")' "$_cm_ran"), although no listed test failed"
elif [ "$_cm_pass" -eq 0 ]; then
  RESULT="NO EVIDENCE" REASON="no test was executed"
else
  RESULT="TESTS PASSED" REASON="every executed listed test passed"
fi

REASON="$(printf '%s\n' "$REASON" | _cm_plain)"

# ---------- Write ----------
if [ "$RESULT" = "NO EVIDENCE" ]; then
  # Keep per-file data when the only reason is skipped tests (a macOS record
  # may cover them). Other reasons (changed checkout, runner failure, etc.)
  # always use the skipped document.
  _cm_has_skips=0
  if [ "$REASON" = "no test was executed" ]; then
    _cm_has_skips="$(jq -r '[.suites[] | (.files // [.])[] | select(has("file")) | .skip_count // 0] | add // 0' "$_cm_ran" 2>/dev/null)" || _cm_has_skips=0
  fi
  if [ "${_cm_has_skips:-0}" -gt 0 ] 2>/dev/null; then
    cp "$_cm_ran" "$WORK/evidence"
  elif [ "$_cm_planned" = "true" ] && [ -z "$_cm_changes" ] && [ "$_cm_rc" -eq 0 ] && [ "$_cm_named" = "$HEAD_SHA" ]; then
    # The results per file are kept. A non-zero exit code or a time limit in them
    # stops a PASSED; without one, "skipped" does.
    jq --arg reason "$REASON" --argjson nonzero "$_cm_nonzero" \
      '.skipped = ($nonzero | not) | .diagnostics |= (. - [$reason]) + [$reason]' "$_cm_ran" > "$WORK/evidence"
  else
    # A document that cannot back a PASSED: skipped, no suites, no commit.
    jq -n --arg reason "$REASON" '{tier:"none", context:"local", wall_clock_seconds:0,
      skipped:true, bridge_used:false, suites:[], diagnostics:[$reason]}' > "$WORK/evidence"
  fi
else
  cp "$_cm_ran" "$WORK/evidence"
fi

EVIDENCE="$OUT_DIR/$STORY_KEY-$HEAD_SHA-check-merged-evidence.json"
_cm_pass_suffix=""
[ "$ROUND" = 1 ] || _cm_pass_suffix="-pass$ROUND"
REPORT="$OUT_DIR/$STORY_KEY-$HEAD_SHA-check-merged-report$_cm_pass_suffix.md"
{
  if [ -n "$FROM_WORKTREE" ]; then
    printf '# Test Automation check of story %s before merge\n\n' "$STORY_KEY"
  else
    printf '# Test Automation check of merged story %s\n\n' "$STORY_KEY"
  fi
  printf -- '- **Result:** %s: %s\n' "$RESULT" "$REASON"
  printf -- '- **Commit:** %s\n' "$HEAD_SHA"
  [ -z "$RUN_ID" ] || printf -- '- **Review run:** %s\n' "$RUN_ID"
  printf -- '- **Review round:** %s\n' "$ROUND"
  printf -- '- **Checked at:** %s (process %s)\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$$"
  printf -- '- **Code tree:** %s\n' "$CODE_TREE"
  [ -z "$FROM_WORKTREE" ] || printf -- '- **Story worktree:** %s (the code tree is a temporary copy of its last commit and is removed after the run)\n' "$FROM_WORKTREE"
  printf -- '- **Story file:** %s\n' "$STORY_FILE"
  printf -- '- **Evidence:** %s\n' "$EVIDENCE"
  printf -- '- **Tests executed:** %s passed, %s failed (skipped tests are not counted)\n' "$_cm_pass" "$_cm_fail"
  printf '\nOnly the test files named in the story File List were run. No test was generated or edited.\n'
  # Per-file report when the evidence has per-file data.
  if [ -f "$_cm_ran" ] && command -v jq >/dev/null 2>&1; then
    _cm_pf_report="$("$PLUGIN_SCRIPTS/review-common/qa-test-runner.sh" --format-per-file-report \
      --evidence "$_cm_ran" --story-file "$STORY_FILE" 2>/dev/null)" || _cm_pf_report=""
    if [ -n "$_cm_pf_report" ]; then
      printf '\n%s\n' "$_cm_pf_report"
    fi
  fi
  _cm_notes="$(jq -r '.diagnostics[] | select(startswith("not run, because") or startswith("not run by this check") or startswith("passed over") or startswith("no stack of") or startswith("options of the project") or startswith("folder names without") or startswith("the go test command of") or startswith("build tags of"))' "$_cm_ran" 2>/dev/null)" || _cm_notes=""
  [ -z "$_cm_notes" ] || printf '%s\n' "$_cm_notes" | awk '{ print "\n**Note:** " $0 }'
  if [ "$_cm_skipped" != "true" ]; then
    printf '\n## Command\n\n```\n%s\n```\n' "$(jq -r '.suites[].command' "$_cm_ran")"
  fi
  if [ -n "$_cm_changes" ]; then
    printf '\n## Changes to the code tree\n\nNothing was deleted or restored. First 100 differences:\n\n```\n%s\n```\n' \
      "$(awk 'NR <= 100' <<<"$_cm_changes")"
  fi
  if [ "$RESULT" = "TESTS FAILED" ]; then
    printf '\n## Failed tests\n\n```\n%s\n```\n' \
      "$(awk '/^not ok / && ++n <= 100' "$WORK/run/qa-tier-output-$HEAD_SHA.log")"
  fi
  if [ "$RESULT" = "NO EVIDENCE" ]; then
    printf '\nThis check cannot back a PASSED on the Test Automation row.\n'
  fi
} | _cm_plain > "$WORK/report"

mkdir -p "$OUT_DIR"
# Each rename is atomic, and only the evidence decides a PASSED.
for _cm_pair in "evidence:$EVIDENCE" "report:$REPORT"; do
  cp "$WORK/${_cm_pair%%:*}" "${_cm_pair#*:}.tmp.$$"
  mv -f "${_cm_pair#*:}.tmp.$$" "${_cm_pair#*:}"
done

printf 'result: %s: %s\ncommit: %s\nevidence: %s\nreport: %s\n' "$RESULT" "$REASON" "$HEAD_SHA" "$EVIDENCE" "$REPORT" | _cm_plain
case "$RESULT" in
  "TESTS PASSED") exit 0 ;;
  "TESTS FAILED") exit 2 ;;
  *) exit 3 ;;
esac
