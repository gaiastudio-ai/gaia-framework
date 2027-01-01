#!/usr/bin/env bash
# refresh-bats-file-timing.sh — Bring .github/bats-file-timing.tsv up to date,
# the measured time of every top-level .bats file (2 columns:
# file<TAB>wall_seconds with a header).
#
# Usage:
#   refresh-bats-file-timing.sh <run-id>... [--repo <owner/repo>] [--output <path>]
#   refresh-bats-file-timing.sh --local-dir <dir>... [--output <path>]
#   refresh-bats-file-timing.sh --measure <file.bats>...
#   refresh-bats-file-timing.sh --prune
#   refresh-bats-file-timing.sh --slower <per-file-timing.tsv>
#
# <run-id>      Take the times from the shard-N-timing artifacts of these CI
#               runs. Each holds profiling/shard-N-per-file-timing.tsv
#               (file<TAB>tests<TAB>wall_seconds with a header row). A file that
#               is in several results of one run gets the longest time, and of
#               several runs the middle one, so that one slow runner does not
#               decide.
# --local-dir   The same with a folder that holds the artifacts of one run; may
#               be repeated, one folder per run.
# --measure     Run only these files here and enter their time. For a new file
#               that no CI run has measured yet. A developer machine is often
#               faster than a CI runner; the next refresh from a run corrects it.
# --prune       Only remove the lines of files that do not exist.
# --slower      Change nothing. Print the files of one shard result that took
#               more than 20 seconds and more than half as long again as their
#               time in the table.
#
# A file without a result keeps its old time and is named. A line of a file that
# does not exist is removed and named. Every other old line must be valid.
# Afterwards run rebalance-shards.sh, which takes the times over.
#
# Requirements: gh (GitHub CLI, for run ids), bats (for --measure)

set -euo pipefail
LC_ALL=C
export LC_ALL

usage() {
  echo "Usage: $0 <workflow-run-id>... [--repo <owner/repo>] [--output <path>]" >&2
  echo "       $0 --local-dir <dir>... [--output <path>]" >&2
  echo "       $0 --measure <file.bats>..." >&2
  echo "       $0 --prune" >&2
  echo "       $0 --slower <per-file-timing.tsv>" >&2
  echo "  Brings .github/bats-file-timing.tsv (2-column: file wall_seconds) up to date." >&2
  exit 1
}

stop() { printf 'ERROR: %s\n' "$1" >&2; exit 1; }

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TESTS_DIR="$REPO_ROOT/plugins/gaia/tests"
TABLE="$REPO_ROOT/.github/bats-file-timing.tsv"
OUTPUT="$TABLE"

MODE=""
REPO_ARG=""
SLOWER=""
RUNS=()
FILES=()

# _mode <mode> — the ways to use the script do not mix.
_mode() {
  [ -z "$MODE" ] || [ "$MODE" = "$1" ] || usage
  MODE="$1"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --local-dir|--output|--repo|--slower)
      [ $# -ge 2 ] && [ -n "$2" ] || usage
      case "$1" in
        --local-dir) _mode local; RUNS+=("$2") ;;
        --output)    OUTPUT="$2" ;;
        --repo)      REPO_ARG="$2" ;;
        --slower)    _mode slower; SLOWER="$2" ;;
      esac
      shift 2 ;;
    --prune)   _mode prune; shift ;;
    --measure) _mode measure; shift ;;
    *.bats)    [ "$MODE" = "measure" ] || usage; FILES+=("$1"); shift ;;
    ''|*[!0-9]*) echo "Unknown argument: $1" >&2; usage ;;
    *)         _mode runs; RUNS+=("$1"); shift ;;
  esac
done
[ -n "$MODE" ] || usage

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# _read <times|results> <file> — the one reader of these tables: prints the
# lines without the header, or names the lines that are wrong and fails.
_read() {
  "$BASH" "$REPO_ROOT/.github/scripts/validate-shard-assignments.sh" --read "$1" "$2"
}

# ---------------------------------------------------------------------------
# --slower
# ---------------------------------------------------------------------------
if [ "$MODE" = "slower" ]; then
  _read times "$TABLE" > "$WORK/times"
  _read results "$SLOWER" > "$WORK/results"
  awk -F'\t' '
    FILENAME == ARGV[1] { time[$1] = $2; next }
    $3 > 20 && ($1 in time) && 2 * $3 > 3 * time[$1] {
      if (!n++) print "### Slower than in the timing table\n"
      print "- `" $1 "`: " $3 " s, in the table " time[$1] " s"
    }' "$WORK/times" "$WORK/results"
  exit 0
fi

# ---------------------------------------------------------------------------
# New times: $WORK/new holds file<TAB>wall_seconds, one line per file
# ---------------------------------------------------------------------------
: > "$WORK/all"
if [ "$MODE" = "measure" ]; then
  [ "${#FILES[@]}" -gt 0 ] || usage
  for f in "${FILES[@]}"; do
    name="${f##*/}"
    [ "$f" = "$name" ] || [ "$f" = "plugins/gaia/tests/$name" ] || stop "not a top-level test file: $f"
    [ -f "$TESTS_DIR/$name" ] || stop "no such file: plugins/gaia/tests/$name"
    echo "Measuring $name..."
    start="$(date +%s)"
    # The same tests as in the shard, one file alone.
    if ! (cd "$REPO_ROOT" && bats --filter-tags '!hardware-dependent' "plugins/gaia/tests/$name") \
         < /dev/null > "$WORK/log" 2>&1; then
      tail -20 "$WORK/log" >&2
      stop "$name failed, so its time says nothing; the table is unchanged"
    fi
    wall=$(($(date +%s) - start))
    [ "$wall" -ge 1 ] || wall=1
    printf '%s\t%s\n' "$name" "$wall" >> "$WORK/all"
  done
elif [ "$MODE" != "prune" ]; then
  n=0
  for run in "${RUNS[@]}"; do
    n=$((n + 1))
    dir="$run"
    if [ "$MODE" = "runs" ]; then
      dir="$WORK/run-$n"
      mkdir "$dir"
      echo "Downloading shard timing artifacts from run $run..."
      if [ -n "$REPO_ARG" ]; then
        gh run download "$run" --repo "$REPO_ARG" -p 'shard-*-timing' -D "$dir" 2>&1
      else
        gh run download "$run" -p 'shard-*-timing' -D "$dir" 2>&1
      fi
    fi
    find "$dir" -name '*-per-file-timing.tsv' -type f | sort > "$WORK/found"
    [ -s "$WORK/found" ] || stop "no per-file timing TSVs found for $run"
    echo "Found $(wc -l < "$WORK/found" | tr -d ' ') shard timing file(s) for $run."
    : > "$WORK/one"
    while IFS= read -r f; do
      _read results "$f" >> "$WORK/one"
    done < "$WORK/found"
    # The longest time of a file in this run.
    awk -F'\t' '$3 + 0 > max[$1] + 0 { max[$1] = $3 } END { for (f in max) print f "\t" max[f] }' \
      "$WORK/one" >> "$WORK/all"
  done
fi
# The middle time over all runs; of two, the longer one.
sort -t"$(printf '\t')" -k1,1 -k2,2n "$WORK/all" | awk -F'\t' '
  function out() { if (n) print name "\t" t[int(n / 2) + 1] }
  $1 != name { out(); name = $1; n = 0 }
  { t[++n] = $2 }
  END { out() }' > "$WORK/measured"

# ---------------------------------------------------------------------------
# Old times: a line goes when its file does not exist or has a new time. What
# stays must be valid.
# ---------------------------------------------------------------------------
find "$TESTS_DIR" -maxdepth 1 -name '*.bats' -exec basename {} \; | sort > "$WORK/files"
if [ -f "$TABLE" ]; then cat "$TABLE" > "$WORK/old"; else printf '#file\twall_seconds\n' > "$WORK/old"; fi

awk -F'\t' -v kept="$WORK/kept" -v new="$WORK/new" -v gone="$WORK/gone" -v unknown="$WORK/unknown" '
  BEGIN { printf "" > kept; printf "" > new; printf "" > gone; printf "" > unknown }
  FILENAME == ARGV[1] { exists[$0] = 1; next }
  FILENAME == ARGV[2] {
    if ($1 in exists) { measured[$1] = 1; print > new } else print $1 > unknown
    next
  }
  FNR == 1 { print > kept; next }
  {
    name = $0
    sub(/[ \t\r].*$/, "", name)
    if (name in measured) next
    if (name ~ /^[A-Za-z0-9_][A-Za-z0-9._-]*\.bats$/ && !(name in exists)) { print name > gone; next }
    print > kept
  }' "$WORK/files" "$WORK/measured" "$WORK/old"

# A refused line has another number in the copy, so its text is what names it.
_read times "$WORK/kept" > "$WORK/kept.rows" 2> "$WORK/faults" || {
  sed "s|^ERROR: .*/kept, line [0-9]*: |ERROR: $TABLE: |" "$WORK/faults" >&2
  stop "nothing written; correct these lines or measure their files again"
}

# _say <file with names> <text>
_say() {
  [ -s "$1" ] || return 0
  printf '%s file(s) %s:\n' "$(wc -l < "$1" | tr -d ' ')" "$2"
  sed 's/^/  /' "$1"
}
cut -f1 "$WORK/kept.rows" > "$WORK/kept.names"
if [ "$MODE" = "runs" ] || [ "$MODE" = "local" ]; then
  _say "$WORK/kept.names" "without a result keep their old time"
fi
_say "$WORK/gone" "removed from the table because they do not exist"
_say "$WORK/unknown" "in the results but not under plugins/gaia/tests, not taken over"

{
  printf '#file\twall_seconds\n'
  sort -t"$(printf '\t')" -k1,1 "$WORK/kept.rows" "$WORK/new"
} > "$WORK/table"
_read times "$WORK/table" > "$WORK/rows"
cat "$WORK/table" > "$OUTPUT"

cut -f1 "$WORK/rows" | sort | comm -23 "$WORK/files" - > "$WORK/without"
if [ -s "$WORK/without" ]; then
  _say "$WORK/without" "still have no time. Measure them with"
  printf '  .github/scripts/refresh-bats-file-timing.sh --measure %s\n' "$(paste -s -d ' ' "$WORK/without")"
fi
awk -F'\t' -v out="$OUTPUT" '{ s += $2 } END { printf "Wrote %s: %d files, %ds total measured time.\n", out, NR, s }' "$WORK/rows"
