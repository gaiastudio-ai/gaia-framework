#!/usr/bin/env bash
# record-guard-run.sh — run a guard of the integration branch over a story's
# change and record the run in the story folder.
#
# A story merged before the guard for one of its criteria existed does not have
# that guard in its tree. This script takes the guard from the commit where it
# is present, runs it over the story's own change and adds the run to
# guard-runs.json next to story.md. The coverage analyzer needs that record to
# count a test-to-AC map entry that names a commit ("ref").
#
# Usage:
#   record-guard-run.sh --story-file <story.md> --ref <commit> \
#     --test-file <path> --base <rev> --head <rev> [--repo <dir>] \
#     -- <guard script> [argument...]
#   record-guard-run.sh --check-format <guard-runs.json>
#
#   --story-file  the story file; its folder receives the record
#   --ref         full 40-character commit that holds the guard and its tests
#   --test-file   the guard's test file, relative to the repository root, as the
#                 map entry names it
#   --base        commit before the story's change
#   --head        the story commit under review
#   --repo        any directory of the repository (default: current directory)
#
# The guard script is a path relative to the repository root. In its arguments,
# {base} and {head} stand for the two commit ids and {repo} for the repository
# root; {base} and {head} are required, so that the guard cannot be run on
# another range than the one recorded. The guard runs in the repository root
# and should read commits, not the files that happen to be checked out.
#
# The files of the ref are extracted to a temporary directory. Nothing is
# checked out and nothing is fetched. When the guard itself changes the work
# tree, the run is not recorded.
#
# --check-format prints the first problem of a record file and exits 1, or
# exits 0 when the file is as this script writes it.
#
# Exit codes:
#   0 — the run is recorded and the guard passed
#   1 — the run is recorded and the guard failed (its own code is in the record)
#   2 — nothing is recorded; the message names the cause
#
# Runs on bash 3.2 with BSD or GNU tools. Needs git and jq.

set -euo pipefail
LC_ALL=C
export LC_ALL
# Read the repository only: no lazy fetch of missing objects, no index refresh.
export GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

die() {
  printf 'record-guard-run.sh: %s\n' "$*" >&2
  exit 2
}

# format_problem <file> — print the first problem of a record file, or nothing.
format_problem() {
  local file="$1" name="guard-runs.json" out
  [ -f "$file" ] && [ -r "$file" ] || { printf '%s cannot be read\n' "$name"; return 0; }
  jq -s '.' "$file" > /dev/null 2>&1 || { printf '%s is not valid JSON\n' "$name"; return 0; }
  out="$(jq -r -s '
    def text: type == "string" and length > 0 and (explode | all(. >= 32 and . != 127));
    def hex($n): type == "string" and length == $n
      and (explode | all((. >= 48 and . <= 57) or (. >= 97 and . <= 102)));
    def stamp: type == "string" and length == 20
      and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
    def unknown($known): [keys[] | select(. as $k | $known | index($k) | not)] | .[0];
    def run_problem:
      if type != "object" then "is not an object"
      elif unknown(["test_file", "command", "ref", "base", "head", "exit_code",
          "output_sha256", "recorded_at"]) != null
        then "has an unknown field " + unknown(["test_file", "command", "ref", "base",
          "head", "exit_code", "output_sha256", "recorded_at"])
      elif .test_file | text | not then "has no valid test_file"
      elif .command | (type == "array" and length > 0 and all(.[]; type == "string")
          and (.[0] | text)
          and any(.[1:][]; contains("{base}")) and any(.[1:][]; contains("{head}"))) | not
        then "has no valid command"
      elif .ref | hex(40) | not then "has no valid ref"
      elif .base | hex(40) | not then "has no valid base"
      elif .head | hex(40) | not then "has no valid head"
      elif .exit_code | (type == "number" and . >= 0 and . <= 255 and floor == .) | not
        then "has no valid exit_code"
      elif .output_sha256 | hex(64) | not then "has no valid output_sha256"
      elif .recorded_at | stamp | not then "has no valid recorded_at"
      else null end;
    if length != 1 or (.[0] | type) != "object" then "must hold one JSON object"
    else .[0]
      | if unknown(["schema_version", "runs"]) != null
          then "has an unknown field " + unknown(["schema_version", "runs"])
        elif .schema_version != 1 then "has no schema_version 1"
        elif (.runs | type) != "array" then "has no runs array"
        else first(.runs | to_entries[] | (.key + 1) as $n
            | (.value | run_problem) | select(. != null) | "run \($n) \(.)") // ""
        end
    end' "$file" 2>/dev/null)" || out="could not be checked"
  [ -z "$out" ] || printf '%s %s\n' "$name" "$out"
}

if [ "${1:-}" = "--check-format" ]; then
  [ "$#" -eq 2 ] || die "--check-format takes one file"
  problem="$(format_problem "$2")"
  [ -n "$problem" ] || exit 0
  printf '%s\n' "$problem"
  exit 1
fi

# --- Arguments ---

STORY_FILE="" REF="" TEST_FILE="" BASE="" HEAD_REV="" REPO="."
while [ "$#" -gt 0 ]; do
  case "$1" in
    --story-file|--ref|--test-file|--base|--head|--repo)
      [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"
      case "$1" in
        --story-file) STORY_FILE="$2" ;;
        --ref) REF="$2" ;;
        --test-file) TEST_FILE="$2" ;;
        --base) BASE="$2" ;;
        --head) HEAD_REV="$2" ;;
        --repo) REPO="$2" ;;
      esac
      shift 2 ;;
    --) shift; break ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$STORY_FILE" ] || die "missing required --story-file"
[ -n "$REF" ] || die "missing required --ref"
[ -n "$TEST_FILE" ] || die "missing required --test-file"
[ -n "$BASE" ] || die "missing required --base"
[ -n "$HEAD_REV" ] || die "missing required --head"
[ "$#" -gt 0 ] || die "no guard command given after --"
command -v jq > /dev/null 2>&1 || die "jq is required"

[ "${STORY_FILE##*/}" = "story.md" ] || die "the story file must be named story.md: $STORY_FILE"
[ -f "$STORY_FILE" ] || die "story file not found: $STORY_FILE"
FOLDER="$(cd "$(dirname "$STORY_FILE")" && pwd -P)" || die "cannot open the story folder of $STORY_FILE"
RECORD="$FOLDER/guard-runs.json"

case "$REF" in
  *[!0123456789abcdef]*) die "--ref must be a full 40-character commit id: $REF" ;;
esac
[ "${#REF}" -eq 40 ] || die "--ref must be a full 40-character commit id: $REF"

TOP="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" && [ -n "$TOP" ] \
  || die "not in a git work tree: $REPO"
[ "$(git -C "$TOP" cat-file -t "$REF" 2>/dev/null || true)" = "commit" ] \
  || die "$REF is not a commit of the repository"
base_id="$(git -C "$TOP" rev-parse --verify --quiet "$BASE^{commit}" 2>/dev/null)" \
  || die "the base $BASE is not a commit of the repository"
head_id="$(git -C "$TOP" rev-parse --verify --quiet "$HEAD_REV^{commit}" 2>/dev/null)" \
  || die "the head $HEAD_REV is not a commit of the repository"
[ "$base_id" != "$head_id" ] || die "base and head are the same commit: the guard would see no change"

# need_file_at_ref <path> — a path from the repository root, present at the ref.
need_file_at_ref() {
  case "$1" in
    /*|./*|../*) die "give a path relative to the repository root: $1" ;;
  esac
  [ "$(git -C "$TOP" cat-file -t "$REF:$1" 2>/dev/null || true)" = "blob" ] \
    || die "$1 is not a file at $REF"
}
need_file_at_ref "$TEST_FILE"
need_file_at_ref "$1"

has_base=0 has_head=0
for arg in "${@:2}"; do
  case "$arg" in *"{base}"*) has_base=1 ;; esac
  case "$arg" in *"{head}"*) has_head=1 ;; esac
done
[ "$has_base" -eq 1 ] && [ "$has_head" -eq 1 ] \
  || die "the guard arguments must hold {base} and {head}, or the run is not tied to the change"

if [ -e "$RECORD" ] || [ -L "$RECORD" ]; then
  problem="$(format_problem "$RECORD")"
  [ -z "$problem" ] || die "$problem; it is left as it is"
fi

# --- Extract the ref and run the guard ---

WORK="$(mktemp -d "${TMPDIR:-/tmp}/guard-run-XXXXXX")" || die "cannot create a temporary directory"
record_tmp=""
trap 'rm -rf "$WORK"; [ -z "$record_tmp" ] || rm -f "$record_tmp"' EXIT

# An index of its own keeps the repository's index and work tree untouched.
mkdir "$WORK/tree"
GIT_INDEX_FILE="$WORK/index" git -C "$TOP" read-tree "$REF" > "$WORK/extract" 2>&1 \
  && GIT_INDEX_FILE="$WORK/index" git -C "$TOP" checkout-index -a -q --prefix="$WORK/tree/" \
    >> "$WORK/extract" 2>&1 \
  || die "cannot extract $REF: $(tail -n 1 "$WORK/extract")"
[ -x "$WORK/tree/$1" ] || die "the guard $1 is not executable at $REF"

# substitute <text> <token> <value> — replace every token; result in SUBST.
substitute() {
  local rest="$1" out=""
  while :; do
    case "$rest" in
      *"$2"*) out="$out${rest%%"$2"*}$3"; rest="${rest#*"$2"}" ;;
      *) break ;;
    esac
  done
  SUBST="$out$rest"
}

: > "$WORK/command"
run_args=()
for arg in "$@"; do
  jq -n --arg a "$arg" '$a' >> "$WORK/command"
  # The repository path goes last: what it holds is never replaced again.
  substitute "$arg" "{base}" "$base_id"
  substitute "$SUBST" "{head}" "$head_id"
  substitute "$SUBST" "{repo}" "$TOP"
  run_args+=("$SUBST")
done
run_args[0]="$WORK/tree/$1"

# tree_state — what the guard must leave unchanged.
tree_state() {
  git -C "$TOP" rev-parse HEAD
  git -C "$TOP" symbolic-ref -q HEAD || true
  git -C "$TOP" status --porcelain --untracked-files=all
  git -C "$TOP" diff --no-ext-diff --no-textconv HEAD | git -C "$TOP" hash-object --stdin
}

before="$(tree_state)" || die "cannot read the state of the work tree $TOP"
guard_rc=0
(cd "$TOP" && exec "${run_args[@]}") > "$WORK/output" 2>&1 < /dev/null || guard_rc=$?
after="$(tree_state)" || die "cannot read the state of the work tree $TOP"
cat "$WORK/output"
[ "$before" = "$after" ] || die "the guard changed the work tree $TOP; the run is not recorded"

# --- Write the record ---

if command -v shasum > /dev/null 2>&1; then
  hash="$(shasum -a 256 < "$WORK/output" | cut -d' ' -f1)"
elif command -v sha256sum > /dev/null 2>&1; then
  hash="$(sha256sum < "$WORK/output" | cut -d' ' -f1)"
else
  die "no sha256 tool available (need shasum or sha256sum)"
fi

if [ -f "$RECORD" ]; then
  cat "$RECORD" > "$WORK/old" || die "cannot read $RECORD"
else
  printf '{"schema_version":1,"runs":[]}\n' > "$WORK/old"
fi
record_tmp="$FOLDER/.guard-runs.json.$$.tmp"
jq --slurpfile command "$WORK/command" \
  --arg test_file "$TEST_FILE" --arg ref "$REF" --arg base "$base_id" --arg head "$head_id" \
  --argjson exit_code "$guard_rc" --arg hash "$hash" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '.runs += [{test_file: $test_file, command: $command, ref: $ref, base: $base, head: $head,
     exit_code: $exit_code, output_sha256: $hash, recorded_at: $at}]' \
  "$WORK/old" > "$record_tmp" || die "cannot write $RECORD"
problem="$(format_problem "$record_tmp")"
[ -z "$problem" ] || die "$problem; the run is not recorded"
mv -f "$record_tmp" "$RECORD" || die "cannot write $RECORD"
record_tmp=""

printf 'record-guard-run.sh: guard exit %d recorded in %s\n' "$guard_rc" "$RECORD"
[ "$guard_rc" -eq 0 ] || exit 1
exit 0
