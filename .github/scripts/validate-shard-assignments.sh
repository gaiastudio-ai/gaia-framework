#!/usr/bin/env bash
# validate-shard-assignments.sh — CI guard for the two tables that spread the
# top-level .bats files under plugins/gaia/tests/ over the shards of
# plugin-ci.yml, and the only reader of these tables for the scripts around it.
#
#   .github/bats-file-timing.tsv         file<TAB>wall_seconds, first line is
#                                        the header "#file<TAB>wall_seconds"
#   .github/bats-shard-assignments.tsv   shard<TAB>file<TAB>wall_seconds,
#                                        lines beginning with "#" are comments
#
# Usage:
#   validate-shard-assignments.sh [root]            check both tables
#   validate-shard-assignments.sh --list N [root]   print the files of shard N,
#                                                   the longest time first
#   validate-shard-assignments.sh --read KIND FILE  print the lines of one table
#                                                   without header and comments.
#                                                   KIND: times, shards, or
#                                                   results (what a shard job
#                                                   measured: file, tests,
#                                                   wall_seconds with a header)
#
# A line is valid or it is refused by its number: nothing is passed over. Times
# are whole seconds from 1 to 99999.
#
# The check fails when a file has no time or no shard, stands in two shards or
# in a shard the workflow does not start, when a line belongs to no file, when
# the times of the two tables differ, or when a shard is empty. It names every
# such file and prints the commands that repair the tables.
#
# Exit codes: 0 all is well; 1 a table is wrong or cannot be read.
#
# Runs on bash 3.2 and with BSD tools.

set -euo pipefail
LC_ALL=C
export LC_ALL

ME="validate-shard-assignments.sh"
SCRIPTS=".github/scripts"
TAB="$(printf '\t')"

stop() { printf 'ERROR: %s: %s\n' "$ME" "$1" >&2; exit 1; }

# _parse <times|shards|results> <file>
# Prints every valid line as it is. A line that is not valid is printed as
# "!<TAB>line number<TAB>file name or -<TAB>hand or -<TAB>reason and line".
# "hand" marks a fault that measuring the file again does not repair.
_parse() {
  [ -f "$2" ] && [ -r "$2" ] || stop "table not found: $2"
  if [ "$(tr -d '\000' < "$2" | wc -c)" -ne "$(wc -c < "$2")" ]; then
    printf '!\t1\t-\thand\tthe table holds NUL bytes\n'
    return 0
  fi
  awk -F'\t' -v kind="$1" '
    function fault(reason, hand,    shown, name) {
      name = $0
      if (kind == "shards") sub(/^[0-9A-Za-z]*[ \t]+/, "", name)
      sub(/[ \t\r].*$/, "", name)
      if (!named(name)) name = "-"
      shown = $0
      gsub(/\t/, "<TAB>", shown)
      gsub(/[[:cntrl:]]/, "?", shown)
      printf "!\t%d\t%s\t%s\t%s: \"%s\"\n", NR, name, (hand ? "hand" : "-"), reason, shown
    }
    function named(n) { return n ~ /^[A-Za-z0-9_][A-Za-z0-9._-]*\.bats$/ }
    function whole(n) { return n ~ /^[1-9][0-9]*$/ && length(n) <= 5 }
    BEGIN {
      columns = (kind == "times") ? 2 : 3
      header = (kind == "times") ? "#file\twall_seconds" : "file\ttests\twall_seconds"
      file = (kind == "shards") ? 2 : 1
    }
    kind != "shards" && NR == 1 {
      if ($0 != header) { shown = header; gsub(/\t/, "<TAB>", shown); fault("the first line must be \"" shown "\"", 1) }
      next
    }
    kind == "shards" && /^#/ { next }
    /\r$/              { fault("Windows line end", 1); next }
    NF != columns      { fault("not " columns " columns with one tab between them"); next }
    !named($file)      { fault("not the name of a .bats file"); next }
    kind == "shards" && !(whole($1) && length($1) <= 2) { fault("not a shard number"); next }
    kind == "results" && $2 !~ /^(0|[1-9][0-9]*)$/ { fault("not a number of tests"); next }
    !whole($columns)   { fault("the time is not a whole number from 1 to 99999"); next }
    kind != "results" && ($file in seen) { fault("the file already stands in line " seen[$file]); next }
    { seen[$file] = NR; print }
    END { if (NR == 0 && kind != "shards") { $0 = ""; NR = 1; fault("the table is empty, its header is missing", 1) } }
  ' "$2"
}

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# _load <times|shards|results> <file>
# The valid lines go to $WORK/<kind>, the faults to $WORK/<kind>.faults and in
# words to stderr. Returns 1 when there is a fault.
_load() {
  _parse "$1" "$2" > "$WORK/$1.all"
  grep -v '^!' "$WORK/$1.all" > "$WORK/$1" || true
  grep '^!' "$WORK/$1.all" > "$WORK/$1.faults" || true
  [ -s "$WORK/$1.faults" ] || return 0
  local line text
  while IFS="$TAB" read -r _ line _ _ text; do
    printf 'ERROR: %s, line %s: %s\n' "$2" "$line" "$text" >&2
  done < "$WORK/$1.faults"
  return 1
}

# _name <text> — name the files that stdin lists, one per line, if there are any.
# Returns 1 when it named one.
_name() {
  local names
  names="$(cat)"
  [ -n "$names" ] || return 0
  printf 'ERROR: %s:\n' "$1" >&2
  printf '%s\n' "$names" | sed 's/^/  /' >&2
  return 1
}

# _workflow_shards <workflow> — the numbers in the matrix of bats-shard, one per
# line. Without yq the list is read from its line.
_workflow_shards() {
  local found=""
  if command -v yq > /dev/null 2>&1; then
    found="$(yq '.jobs.bats-shard.strategy.matrix.shard[]' "$1" 2>/dev/null)" || found=""
  fi
  if [ -z "$found" ]; then
    found="$(sed -n 's/^[[:space:]][[:space:]]*shard:[[:space:]]*\[\(.*\)\].*$/\1/p' "$1" \
      | head -1 | tr ',' '\n' | tr -d ' ')"
  fi
  printf '%s\n' "$found"
}

# ---------------------------------------------------------------------------
# --read and --list
# ---------------------------------------------------------------------------
case "${1:-}" in
  --read)
    [ $# -eq 3 ] || stop "--read needs a kind and a file"
    case "$2" in times|shards|results) ;; *) stop "unknown kind of table: $2" ;; esac
    _load "$2" "$3" || exit 1
    cat "$WORK/$2"
    exit 0
    ;;
  --list)
    [ $# -ge 2 ] || stop "--list needs the number of a shard"
    _load shards "${3:-.}/.github/bats-shard-assignments.tsv" || exit 1
    awk -F'\t' -v s="$2" '$1 == s { print $3 "\t" $2 }' "$WORK/shards" \
      | sort -t"$TAB" -k1,1nr -k2,2 | cut -f2 > "$WORK/list"
    [ -s "$WORK/list" ] || stop "shard $2 has no files assigned"
    cat "$WORK/list"
    exit 0
    ;;
  -*) stop "unknown option: $1" ;;
esac

# ---------------------------------------------------------------------------
# The check
# ---------------------------------------------------------------------------
REPO_ROOT="${1:-.}"
ASSIGNMENT_FILE="$REPO_ROOT/.github/bats-shard-assignments.tsv"
TIMING_FILE="$REPO_ROOT/.github/bats-file-timing.tsv"
WORKFLOW_FILE="$REPO_ROOT/.github/workflows/plugin-ci.yml"
TESTS_DIR="$REPO_ROOT/plugins/gaia/tests"

times_wrong=0
shards_wrong=0
rc=0

_load times "$TIMING_FILE" || times_wrong=1
_load shards "$ASSIGNMENT_FILE" || shards_wrong=1

find "$TESTS_DIR" -maxdepth 1 -name '*.bats' -exec basename {} \; | sort -u > "$WORK/actual.all"
grep -E '^[A-Za-z0-9_][A-Za-z0-9._-]*\.bats$' "$WORK/actual.all" > "$WORK/actual" || true
comm -23 "$WORK/actual.all" "$WORK/actual" \
  | _name "these .bats files need a name of letters, digits, dot, dash and underscore only" || rc=1

for kind in times shards; do
  column=1
  [ "$kind" = "times" ] || column=2
  cut -f"$column" "$WORK/$kind" | sort -u > "$WORK/$kind.names"
  # Files of refused lines were named with their line already.
  cut -f3 "$WORK/$kind.faults" | grep -vx -- '-' | sort -u > "$WORK/$kind.refused" || true
  sort -u "$WORK/$kind.names" "$WORK/$kind.refused" > "$WORK/$kind.known"
done

comm -23 "$WORK/actual" "$WORK/times.known" \
  | _name "the following .bats files have no time in $TIMING_FILE" || times_wrong=1
comm -13 "$WORK/actual" "$WORK/times.names" \
  | _name "the following files have a time in $TIMING_FILE but do not exist" || times_wrong=1
comm -23 "$WORK/actual" "$WORK/shards.known" \
  | _name "the following .bats files are not assigned to any shard" || shards_wrong=1
comm -13 "$WORK/actual" "$WORK/shards.names" \
  | _name "the following files are in the shard assignment but do not exist" || shards_wrong=1
awk -F'\t' 'NR == FNR { time[$1] = $2; next }
    ($2 in time) && time[$2] != $3 { print $2 ": " $3 " s in the shard table, " time[$2] " s in the timing table" }
  ' "$WORK/times" "$WORK/shards" \
  | _name "the two tables hold different times" || shards_wrong=1

# The shards of the workflow must be 1..N, and each of them needs a file.
if [ -f "$WORKFLOW_FILE" ]; then
  _workflow_shards "$WORKFLOW_FILE" > "$WORK/wanted"
  if ! awk '$0 != NR { bad = 1 } END { exit bad }' "$WORK/wanted"; then
    printf 'ERROR: the shards of the job bats-shard in %s are not the numbers 1, 2, 3 and so on, or cannot be read\n' \
      "$WORKFLOW_FILE" >&2
    rc=1
  else
    n_shards="$(wc -l < "$WORK/wanted" | tr -d ' ')"
    awk -F'\t' -v n="$n_shards" '$1 > n + 0 { print $2 ": shard " $1 }' "$WORK/shards" \
      | _name "the workflow starts $n_shards shards, so the following files would never run" || shards_wrong=1
    s=1
    while [ "$s" -le "$n_shards" ]; do
      if ! cut -f1 "$WORK/shards" | grep -x "$s" > /dev/null; then
        printf 'ERROR: shard %s has no files assigned in %s\n' "$s" "$ASSIGNMENT_FILE" >&2
        shards_wrong=1
      fi
      s=$((s + 1))
    done
  fi
fi

# ---------------------------------------------------------------------------
# How to repair it
# ---------------------------------------------------------------------------
if [ "$times_wrong" -eq 1 ] || [ "$shards_wrong" -eq 1 ]; then
  rc=1
  {
    printf '\nTo repair the tables, run this in the root of the repository and commit both tables:\n'
    awk -F'\t' '$4 == "hand" || $3 == "-" { print $2 }' "$WORK/times.faults" > "$WORK/hand"
    if [ -s "$WORK/hand" ]; then
      printf '# First correct or delete by hand in %s: line %s\n' "$TIMING_FILE" "$(paste -s -d ' ' "$WORK/hand")"
    fi
    awk -F'\t' '$4 != "hand" && $3 != "-" { print $3 }' "$WORK/times.faults" | sort -u > "$WORK/again"
    { comm -23 "$WORK/actual" "$WORK/times.known"; comm -12 "$WORK/actual" "$WORK/again"; } \
      | sort -u > "$WORK/measure"
    { comm -13 "$WORK/actual" "$WORK/times.names"; comm -13 "$WORK/actual" "$WORK/again"; } \
      | sort -u > "$WORK/gone"
    if [ -s "$WORK/measure" ]; then
      printf '# Runs only these files and enters their time:\n'
      printf '  %s/refresh-bats-file-timing.sh --measure %s\n' "$SCRIPTS" "$(paste -s -d ' ' "$WORK/measure")"
    fi
    if [ -s "$WORK/gone" ]; then
      printf '# Removes the lines of files that do not exist:\n'
      printf '  %s/refresh-bats-file-timing.sh --prune\n' "$SCRIPTS"
    fi
    printf '# Spreads all files over the shards by their times:\n'
    printf '  %s/rebalance-shards.sh\n' "$SCRIPTS"
  } >&2
fi

if [ "$rc" -eq 0 ]; then
  count="$(wc -l < "$WORK/actual" | tr -d ' ')"
  echo "OK: all $count top-level .bats files have a time and are assigned to exactly one shard."
fi

exit "$rc"
