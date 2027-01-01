#!/usr/bin/env bats
# validate-shard-assignments.bats — tests for the shard-assignment validator
# script (.github/scripts/validate-shard-assignments.sh).
#
# Covers the membership check (unassigned / stale files), the empty-shard check
# that reads the shard count from the workflow matrix, the form of both tables,
# the comparison of their times, and the spread that writes the shard table.

load 'test_helper.bash'

setup() {
  common_setup

  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  VALIDATOR="$REPO_ROOT/.github/scripts/validate-shard-assignments.sh"

  # Build a minimal fake repo tree inside the per-test temp dir.
  FAKE_ROOT="$BATS_TEST_TMPDIR/fake-repo"
  mkdir -p "$FAKE_ROOT/.github/scripts"
  mkdir -p "$FAKE_ROOT/.github/workflows"
  mkdir -p "$FAKE_ROOT/plugins/gaia/tests"

  export REPO_ROOT VALIDATOR FAKE_ROOT
}

teardown() { common_teardown; }

# --- helpers ---

_write_workflow() {
  # Write a minimal workflow file with the given shard array.
  local shard_array="${1:-[1, 2, 3, 4, 5]}"
  cat > "$FAKE_ROOT/.github/workflows/plugin-ci.yml" <<EOF
jobs:
  bats-shard:
    strategy:
      matrix:
        shard: ${shard_array}
EOF
}

_write_tsv() {
  # Write a shard assignment TSV with the given lines (shard<TAB>file<TAB>time)
  # and a timing table with the same files and times.
  {
    printf '# shard\tfile\twall_seconds\n'
    for line in "$@"; do
      printf '%s\n' "$line"
    done
  } > "$FAKE_ROOT/.github/bats-shard-assignments.tsv"
  {
    printf '#file\twall_seconds\n'
    for line in "$@"; do
      printf '%s\n' "$line" | cut -f2,3
    done
  } > "$FAKE_ROOT/.github/bats-file-timing.tsv"
}

_write_times() {
  # Write only the timing table, one "file<TAB>time" per argument.
  {
    printf '#file\twall_seconds\n'
    for line in "$@"; do
      printf '%s\n' "$line"
    done
  } > "$FAKE_ROOT/.github/bats-file-timing.tsv"
}

_copy_scripts() {
  # The scripts work on the repository they lie in, so the fake one gets copies.
  local s
  for s in rebalance-shards refresh-bats-file-timing validate-shard-assignments; do
    cp "$REPO_ROOT/.github/scripts/$s.sh" "$FAKE_ROOT/.github/scripts/$s.sh"
  done
  SPREAD="$FAKE_ROOT/.github/scripts/rebalance-shards.sh"
  TIMES="$FAKE_ROOT/.github/bats-file-timing.tsv"
  SHARDS="$FAKE_ROOT/.github/bats-shard-assignments.tsv"
}

_mock_bats() {
  # A stand-in for bats that writes down which files it was asked to run and
  # ends with the given exit code.
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  {
    printf '#!/usr/bin/env bash\n'
    printf 'for a in "$@"; do case "$a" in *.bats) basename "$a" >> "%s";; esac; done\n' \
      "$BATS_TEST_TMPDIR/ran"
    printf 'exit %s\n' "${1:-0}"
  } > "$BATS_TEST_TMPDIR/bin/bats"
  chmod +x "$BATS_TEST_TMPDIR/bin/bats"
}

_run_printed_commands() {
  # Run the commands the last output names, in their order, in the fake repo.
  local commands
  commands="$(grep -E '^ *\.github/scripts/[a-z-]+\.sh' <<< "$output")"
  ( cd "$FAKE_ROOT" && PATH="$BATS_TEST_TMPDIR/bin:$PATH" bash -e -c "$commands" )
}

_says() {
  # The last output holds this text; show the output when it does not.
  if ! grep -qF -- "$1" <<< "$output"; then
    printf 'not found: %s\nin:\n%s\n' "$1" "$output" >&2
    return 1
  fi
}

_says_not() {
  if grep -qF -- "$1" <<< "$output"; then
    printf 'found: %s\nin:\n%s\n' "$1" "$output" >&2
    return 1
  fi
}

_create_bats_file() {
  # Create an empty .bats file in the fake test directory.
  touch "$FAKE_ROOT/plugins/gaia/tests/$1"
}

# --- real-repo smoke tests ---

@test "validator: real repo passes validation" {
  run bash "$VALIDATOR" "$REPO_ROOT"
  [ "$status" -eq 0 ]
}

@test "validator: real TSV has no empty shards" {
  run bash "$VALIDATOR" "$REPO_ROOT"
  [ "$status" -eq 0 ]
  # Should NOT contain any empty-shard error.
  ! grep -qF 'has no files assigned' <<< "$output"
}

# --- synthetic tests: membership ---

@test "validator: passes when all files are assigned and no extras" {
  _create_bats_file "foo.bats"
  _create_bats_file "bar.bats"
  _write_tsv "1	foo.bats	10" "2	bar.bats	5"
  _write_workflow "[1, 2]"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 0 ]
  grep -qF 'OK' <<< "$output"
}

@test "validator: fails when a .bats file is unassigned" {
  _create_bats_file "foo.bats"
  _create_bats_file "bar.bats"
  _create_bats_file "new.bats"
  _write_tsv "1	foo.bats	10" "2	bar.bats	5"
  _write_workflow "[1, 2]"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  grep -qF 'new.bats' <<< "$output"
}

@test "validator: fails when assignment references a stale file" {
  _create_bats_file "foo.bats"
  _write_tsv "1	foo.bats	10" "2	gone.bats	5"
  _write_workflow "[1, 2]"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  grep -qF 'gone.bats' <<< "$output"
}

# --- synthetic tests: empty-shard check ---

@test "validator: fails when a shard has no files assigned" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  # Both files assigned to shard 1; shard 2 is empty.
  _write_tsv "1	a.bats	10" "1	b.bats	5"
  _write_workflow "[1, 2]"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  grep -qF 'shard 2 has no files assigned' <<< "$output"
}

@test "validator: empty-shard check works with five shards" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _create_bats_file "c.bats"
  _create_bats_file "d.bats"
  _create_bats_file "e.bats"
  _write_tsv "1	a.bats	10" "2	b.bats	5" "3	c.bats	5" "4	d.bats	5" "5	e.bats	5"
  _write_workflow "[1, 2, 3, 4, 5]"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 0 ]
  grep -qF 'OK' <<< "$output"
}

@test "validator: empty-shard names the missing shard" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _create_bats_file "c.bats"
  # Shards 1 and 3 have files; shard 2 is empty.
  _write_tsv "1	a.bats	10" "1	b.bats	5" "3	c.bats	5"
  _write_workflow "[1, 2, 3]"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  grep -qF 'shard 2 has no files assigned' <<< "$output"
}

@test "validator: gracefully skips empty-shard check when workflow is missing" {
  _create_bats_file "a.bats"
  _write_tsv "1	a.bats	10"
  # No workflow file at all.
  rm -f "$FAKE_ROOT/.github/workflows/plugin-ci.yml"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 0 ]
  grep -qF 'OK' <<< "$output"
}

# --- synthetic tests: times ---

@test "validator: a file without a time is named and the printed commands repair it" {
  _copy_scripts
  _create_bats_file "old.bats"
  _create_bats_file "new.bats"
  _write_tsv "1	old.bats	10" "2	new.bats	5"
  _write_times "old.bats	10"
  _write_workflow "[1, 2]"
  sed 's/^N_SHARDS=.*/N_SHARDS=2/' "$SPREAD" > "$SPREAD.two"
  mv "$SPREAD.two" "$SPREAD"
  chmod +x "$FAKE_ROOT"/.github/scripts/*.sh

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'new.bats'
  _says 'refresh-bats-file-timing.sh --measure new.bats'

  # Only the new file is run, and afterwards the check passes.
  _mock_bats
  _run_printed_commands
  [ "$(cat "$BATS_TEST_TMPDIR/ran")" = "new.bats" ]
  grep -qx 'old.bats	10' "$TIMES"
  grep -qxE 'new.bats	[1-9][0-9]*' "$TIMES"
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 0 ]
}

@test "validator: a file that fails while it is measured gets no time" {
  _copy_scripts
  _create_bats_file "old.bats"
  _create_bats_file "new.bats"
  _write_tsv "1	old.bats	10" "2	new.bats	5"
  _write_times "old.bats	10"
  _write_workflow "[1, 2]"
  chmod +x "$FAKE_ROOT"/.github/scripts/*.sh
  cp "$TIMES" "$BATS_TEST_TMPDIR/before"

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _mock_bats 1
  run _run_printed_commands
  [ "$status" -ne 0 ]
  _says 'new.bats'
  cmp "$TIMES" "$BATS_TEST_TMPDIR/before"
}

@test "validator: a time of a file that is gone is named and the printed commands repair it" {
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _write_tsv "1	a.bats	10" "2	b.bats	5"
  _write_times "a.bats	10" "b.bats	5" "gone.bats	7"
  _write_workflow "[1, 2]"
  sed 's/^N_SHARDS=.*/N_SHARDS=2/' "$SPREAD" > "$SPREAD.two"
  mv "$SPREAD.two" "$SPREAD"
  chmod +x "$FAKE_ROOT"/.github/scripts/*.sh

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'gone.bats'
  _mock_bats
  _run_printed_commands
  # Nothing had to be measured for this.
  [ ! -e "$BATS_TEST_TMPDIR/ran" ]
  [ "$(cat "$TIMES")" = "#file	wall_seconds
a.bats	10
b.bats	5" ]
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 0 ]
}

@test "validator: a time that is not a whole number above zero is named with its command" {
  _create_bats_file "good.bats"
  _create_bats_file "bad.bats"
  _write_workflow "[1, 2]"
  local value
  for value in 0 1.5 -3 +5 007 1e3 five '' ' 5' '5 ' 100000 99999999999999999999999; do
    _write_tsv "1	good.bats	10" "2	bad.bats	5"
    _write_times "good.bats	10" "bad.bats	$value"
    run bash "$VALIDATOR" "$FAKE_ROOT"
    if [ "$status" -ne 1 ]; then
      printf 'accepted the time "%s"\n' "$value" >&2
      return 1
    fi
    _says 'bad.bats'
    _says 'line 3'
    _says 'refresh-bats-file-timing.sh --measure bad.bats'
  done
}

@test "validator: Windows line ends are named and not answered with a measurement" {
  _create_bats_file "a.bats"
  _write_tsv "1	a.bats	10"
  _write_workflow "[1]"
  printf '#file\twall_seconds\na.bats\t10\r\n' > "$FAKE_ROOT/.github/bats-file-timing.tsv"
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'line 2'
  _says 'Windows line end'
  _says 'by hand'
  _says_not '--measure'
}

@test "validator: different times in the two tables are named and the printed command repairs it" {
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _write_tsv "1	a.bats	10" "2	b.bats	5"
  _write_times "a.bats	10" "b.bats	44"
  _write_workflow "[1, 2]"
  sed 's/^N_SHARDS=.*/N_SHARDS=2/' "$SPREAD" > "$SPREAD.two"
  mv "$SPREAD.two" "$SPREAD"
  chmod +x "$FAKE_ROOT"/.github/scripts/*.sh

  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'b.bats'
  _says '44'
  _says 'rebalance-shards.sh'
  _says_not 'a.bats'
  _says_not '--measure'
  _run_printed_commands
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 0 ]
}

@test "validator: every faulty file is named in one go" {
  local f
  for f in a b c d ok; do _create_bats_file "$f.bats"; done
  _write_workflow "[1, 2]"
  _write_tsv "1	a.bats	10" "2	b.bats	5" "1	c.bats	3" "2	d.bats	4" "2	ok.bats	4"
  _write_times "a.bats	0" "c.bats	3" "gone.bats	7" "d.bats	9" "ok.bats	4"
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'a.bats'
  _says 'b.bats'
  _says 'gone.bats'
  _says 'd.bats'
  _says_not 'ok.bats'
}

# --- synthetic tests: form of the shard table ---

@test "validator: a line of the shard table in another form is refused and named" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _write_workflow "[1, 2]"
  local line
  for line in '2	b.bats	5\r' '2 b.bats 5' '2	b.bats' '2	b.bats	5	x' '2	b.bats	5	' \
              'x	b.bats	5' '0	b.bats	5' '02	b.bats	5' '2	../b.bats	5' '' ' '; do
    _write_tsv "1	a.bats	10" "2	b.bats	5"
    { printf '# shard\tfile\twall_seconds\n1\ta.bats\t10\n2\tb.bats\t5\n'
      printf '%b\n' "$line"; } > "$FAKE_ROOT/.github/bats-shard-assignments.tsv"
    run bash "$VALIDATOR" "$FAKE_ROOT"
    if [ "$status" -ne 1 ]; then
      printf 'accepted the line "%s"\n' "$line" >&2
      return 1
    fi
    _says 'line 4'
    _says 'rebalance-shards.sh'
  done
}

@test "validator: a file that stands in two shards is refused and named" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _write_workflow "[1, 2]"
  _write_tsv "1	a.bats	10" "2	b.bats	5" "1	b.bats	5"
  _write_times "a.bats	10" "b.bats	5"
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'line 4'
  _says 'b.bats'
}

@test "validator: a file in a shard that the workflow does not start is refused and named" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _create_bats_file "lost.bats"
  _write_workflow "[1, 2]"
  _write_tsv "1	a.bats	10" "2	b.bats	5" "3	lost.bats	5"
  run bash "$VALIDATOR" "$FAKE_ROOT"
  [ "$status" -eq 1 ]
  _says 'lost.bats'
  _says_not 'a.bats'
}

@test "validator: a workflow whose shards cannot be read or have a gap is refused" {
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _write_tsv "1	a.bats	10" "2	b.bats	5"
  local shards
  for shards in '[1, 3]' '[1, 1]' '[]' 'two'; do
    _write_workflow "$shards"
    run bash "$VALIDATOR" "$FAKE_ROOT"
    if [ "$status" -ne 1 ]; then
      printf 'accepted the shards %s\n' "$shards" >&2
      return 1
    fi
    _says 'plugin-ci.yml'
  done
}

# --- the spread ---

@test "spread: a two-column timing table gives the weights" {
  _copy_scripts
  local f
  for f in a b c d; do _create_bats_file "$f.bats"; done
  _write_times "a.bats	50" "b.bats	40" "c.bats	30" "d.bats	25"
  run bash "$SPREAD" --shards 2 --timing "$TIMES"
  [ "$status" -eq 0 ]
  [ "$(grep -v '^#' "$SHARDS")" = "1	a.bats	50
1	d.bats	25
2	b.bats	40
2	c.bats	30" ]
}

@test "spread: --timing takes the times of another table" {
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  _write_times "a.bats	50" "b.bats	40"
  printf '#file\twall_seconds\na.bats\t7\nb.bats\t60\n' > "$BATS_TEST_TMPDIR/other"
  run bash "$SPREAD" --shards 2 --timing "$BATS_TEST_TMPDIR/other"
  [ "$status" -eq 0 ]
  [ "$(grep -v '^#' "$SHARDS")" = "1	b.bats	60
2	a.bats	7" ]
}

@test "spread: the last line counts without a line break at its end" {
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  printf '#file\twall_seconds\na.bats\t50\nb.bats\t40' > "$TIMES"
  run bash "$SPREAD" --shards 2 --timing "$TIMES"
  [ "$status" -eq 0 ]
  grep -qx '2	b.bats	40' "$SHARDS"
}

@test "spread: a timing table in another form is refused, the line is named, nothing is written" {
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  printf 'untouched\n' > "$SHARDS"
  local line
  for line in 'b.bats\t40\r' 'b.bats 40' 'b.bats' 'b.bats\t3\t40' 'b.bats\t3\t40\t0' \
              'b.bats\t0' 'b.bats\t1.5' 'b.bats\t99999999999999999999' 'b.bats\t' \
              '\t40' 'a.bats\t50' '# b.bats\t40' ''; do
    printf '%b\n' "#file\twall_seconds\na.bats\t50\n$line" > "$TIMES"
    run bash "$SPREAD" --shards 2 --timing "$TIMES"
    if [ "$status" -eq 0 ]; then
      printf 'accepted the line "%s"\n' "$line" >&2
      return 1
    fi
    _says 'line 3'
    [ "$(cat "$SHARDS")" = "untouched" ]
  done
}

@test "spread: a table without its header is refused" {
  # The quick job leaves out the first line, so a file there would lose its time.
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  printf 'untouched\n' > "$SHARDS"
  local content
  for content in 'a.bats\t50\nb.bats\t40\n' '#file\twall_seconds\r\na.bats\t50\r\nb.bats\t40\r\n' ''; do
    printf '%b' "$content" > "$TIMES"
    run bash "$SPREAD" --shards 2 --timing "$TIMES"
    [ "$status" -ne 0 ]
    _says 'line 1'
    [ "$(cat "$SHARDS")" = "untouched" ]
  done
}

@test "spread: a file without a time and a time without a file stop it by name" {
  _copy_scripts
  _create_bats_file "a.bats"
  _create_bats_file "b.bats"
  printf 'untouched\n' > "$SHARDS"
  _write_times "a.bats	50"
  run bash "$SPREAD" --shards 2 --timing "$TIMES"
  [ "$status" -ne 0 ]
  _says 'b.bats'
  _says_not 'a.bats'
  _write_times "a.bats	50" "b.bats	40" "gone.bats	9"
  run bash "$SPREAD" --shards 2 --timing "$TIMES"
  [ "$status" -ne 0 ]
  _says 'gone.bats'
  [ "$(cat "$SHARDS")" = "untouched" ]
}

@test "spread: without options it uses the committed times, and a second run changes nothing" {
  _copy_scripts
  local f n=0
  for f in a b c d e f g h i j; do
    _create_bats_file "$f.bats"
    n=$((n + 7))
    printf '%s.bats\t%s\n' "$f" "$n"
  done > "$BATS_TEST_TMPDIR/rows"
  { printf '#file\twall_seconds\n'; cat "$BATS_TEST_TMPDIR/rows"; } > "$TIMES"
  bash "$SPREAD" > /dev/null
  [ "$(grep -v '^#' "$SHARDS" | cut -f2,3 | sort)" = "$(sort "$BATS_TEST_TMPDIR/rows")" ]
  cp "$SHARDS" "$BATS_TEST_TMPDIR/first"
  bash "$SPREAD" > /dev/null
  cmp "$SHARDS" "$BATS_TEST_TMPDIR/first"
}

# --- the real workflow ---

@test "shards: workflow and spread use the same number, seven, with a limit of 15 minutes" {
  command -v yq > /dev/null
  local wf="$REPO_ROOT/.github/workflows/plugin-ci.yml" f
  local in_workflow
  in_workflow="$(yq '.jobs.bats-shard.strategy.matrix.shard | join(" ")' "$wf")"
  [ "$in_workflow" = "1 2 3 4 5 6 7" ]
  [ "$(yq '.jobs.bats-shard.timeout-minutes' "$wf")" = "15" ]

  _copy_scripts
  for f in a b c d e f g h i j k l; do
    _create_bats_file "$f.bats"
    printf '%s.bats\t5\n' "$f"
  done > "$BATS_TEST_TMPDIR/rows"
  { printf '#file\twall_seconds\n'; cat "$BATS_TEST_TMPDIR/rows"; } > "$TIMES"
  bash "$SPREAD" > /dev/null
  local in_spread
  in_spread="$(grep -v '^#' "$SHARDS" | cut -f1 | sort -u | tr '\n' ' ')"
  [ "$in_spread" = "$in_workflow " ]
}
