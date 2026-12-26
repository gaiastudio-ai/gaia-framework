#!/usr/bin/env bats
# ci-setup-docs-only.bats -- tests for the --docs-only mode of the
# /gaia-ci-setup deterministic generator (skills/gaia-ci-setup/scripts/
# generate-pipeline.sh).  Default-mode tests pin existing behavior;
# docs-only tests verify the new documentation-only code path.

bats_require_minimum_version 1.5.0
load 'test_helper.bash'

GENERATOR="$BATS_TEST_DIRNAME/../skills/gaia-ci-setup/scripts/generate-pipeline.sh"
FINALIZE="$BATS_TEST_DIRNAME/../skills/gaia-ci-setup/scripts/finalize.sh"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# _snap DIR -- sorted file-path + sha256 manifest for every file under DIR.
_snap() {
  find "$1" -type f -print | LC_ALL=C sort | while IFS= read -r _f; do
    _h="$(shasum -a 256 "$_f" | cut -d' ' -f1)"
    printf '%s  %s\n' "$_h" "${_f#"$1"/}"
  done
}

# _snap_diff BEFORE AFTER -- print only the added lines from diff.
_snap_added() {
  diff "$1" "$2" | grep '^>' | sed 's/^> //' || true
}

# _snap_removed BEFORE AFTER -- print only the removed/modified lines.
_snap_removed() {
  diff "$1" "$2" | grep '^<' | sed 's/^< //' || true
}

# _row_field FILE CHECK_NAME FIELD_INDEX -- extract a pipe-delimited field
# from the markdown table row whose Check Name cell exactly matches
# CHECK_NAME.  Field indices: $2 = Check Name, $3 = Job ID, $4 = Status,
# $5 = Runner, $6 = Timeout.
_row_field() {
  local _rf_file="$1" _rf_name="$2" _rf_idx="$3"
  awk -F '|' -v n="$_rf_name" -v i="$_rf_idx" '
  {
    cell = $2
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", cell)
    if (cell == n) {
      f = $i
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", f)
      print f
      exit
    }
  }
  ' "$_rf_file"
}

# _row_field_by_jobid FILE JOB_ID FIELD_INDEX -- like _row_field but matches
# on the Job ID column ($3) instead of Check Name ($2).
_row_field_by_jobid() {
  local _rf_file="$1" _rf_jid="$2" _rf_idx="$3"
  awk -F '|' -v n="$_rf_jid" -v i="$_rf_idx" '
  {
    cell = $3
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", cell)
    if (cell == n) {
      f = $i
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", f)
      print f
      exit
    }
  }
  ' "$_rf_file"
}

# _count_rows FILE NAME -- count how many table rows have NAME in column 2.
_count_rows() {
  awk -F '|' -v n="$2" '
  {
    cell = $2
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", cell)
    if (cell == n) c++
  }
  END { print c + 0 }
  ' "$1"
}

# _col_count FILE NAME -- count pipe-delimited columns in the row for NAME.
_col_count() {
  awk -F '|' -v n="$2" '
  {
    cell = $2
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", cell)
    if (cell == n) { print NF; exit }
  }
  ' "$1"
}

# _run_gen ARGS... -- run the generator with stderr merged into stdout.
_run_gen() {
  "$GENERATOR" "$@" 2>&1
}

# _plant_workflow NAME BODY -- write a workflow YAML file into SCRATCH_REPO.
_plant_workflow() {
  local _pw_dir="$SCRATCH_REPO/.github/workflows"
  mkdir -p "$_pw_dir"
  printf '%s\n' "$2" > "$_pw_dir/$1"
}

# _plant_config BODY -- write project-config.yaml in the project root.
_plant_config() {
  printf '%s\n' "$1" > "$SCRATCH_ROOT/.gaia/config/project-config.yaml"
}

# _multi_stack_config -- a minimal 2-stack config.
_multi_stack_config() {
  cat <<'YAMLEOF'
stacks:
  - name: frontend
    language: node
    paths:
      - "src/frontend/**"
  - name: backend
    language: python
    paths:
      - "src/backend/**"
YAMLEOF
}

# _single_stack_config -- a minimal 1-stack config.
_single_stack_config() {
  cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths:
      - "src/**"
YAMLEOF
}

# _simple_workflow -- a 2-job workflow for content tests.
_simple_workflow() {
  cat <<'YAMLEOF'
name: ci
on:
  pull_request:
    branches: [main, staging]
jobs:
  lint:
    name: lint
    runs-on: ubuntu-latest
    steps:
      - run: echo lint
  build:
    name: build
    runs-on: ubuntu-latest
    steps:
      - run: echo build
YAMLEOF
}

# _build_safe_path -- build a PATH of symlinks that has the basic POSIX
# tools but NOT yq.  Works on both Linux and macOS (macOS: /bin/bash is
# 3.2, must remain reachable).
_build_safe_path() {
  local _safedir="$TEST_TMP/safe-bin"
  mkdir -p "$_safedir"
  local _tool
  for _tool in bash env cat awk sed grep find sort cut printf mkdir \
               mktemp mv rm cp chmod wc diff head tail tr tee shasum \
               dirname basename cd pwd test; do
    local _p
    _p="$(command -v "$_tool" 2>/dev/null || true)"
    [ -n "$_p" ] && [ -f "$_p" ] && ln -sf "$_p" "$_safedir/$_tool" 2>/dev/null || true
  done
  # macOS: ensure /bin/bash is reachable
  if [ -x /bin/bash ]; then
    ln -sf /bin/bash "$_safedir/bash" 2>/dev/null || true
  fi
  printf '%s' "$_safedir"
}

# _art -- shorthand for the expected artifact path.
_art() {
  printf '%s' "$SCRATCH_ROOT/.gaia/artifacts/test-artifacts/ci-setup.md"
}

# ---------------------------------------------------------------------------
# Setup / teardown
# ---------------------------------------------------------------------------

setup() {
  common_setup

  # Fail (not skip) if any tool under test is missing.
  [ -f "$GENERATOR" ] || { printf 'FAIL: generator not found: %s\n' "$GENERATOR" >&2; return 1; }
  [ -f "$FINALIZE" ] || { printf 'FAIL: finalize.sh not found: %s\n' "$FINALIZE" >&2; return 1; }
  command -v yq >/dev/null 2>&1 || { printf 'FAIL: yq not found on PATH\n' >&2; return 1; }

  # Scratch directories -- never use the real HOME or TMPDIR.
  SCRATCH_ROOT="$TEST_TMP/project"
  SCRATCH_REPO="$TEST_TMP/repo"
  SCRATCH_HOME="$TEST_TMP/home"
  SCRATCH_TMPDIR="$TEST_TMP/tmpdir"
  mkdir -p "$SCRATCH_ROOT/.gaia/artifacts/test-artifacts"
  mkdir -p "$SCRATCH_ROOT/.gaia/config"
  mkdir -p "$SCRATCH_REPO/.github/workflows"
  mkdir -p "$SCRATCH_HOME"
  mkdir -p "$SCRATCH_TMPDIR"

  export PROJECT_ROOT="$SCRATCH_ROOT"
  export CLAUDE_PROJECT_ROOT="$SCRATCH_ROOT"
  export HOME="$SCRATCH_HOME"
  export TMPDIR="$SCRATCH_TMPDIR"
  unset GAIA_PARALLEL_EXECUTION 2>/dev/null || true
}

teardown() { common_teardown; }

# ===========================================================================
# Precondition
# ===========================================================================

@test "script under test must exist (fail not skip)" {
  [ -f "$GENERATOR" ]
  [ -f "$FINALIZE" ]
}

# ===========================================================================
# Default-mode backward compatibility (these pass in the RED phase)
# ===========================================================================

@test "default mode: --regenerate gives exact unknown-flag error" {
  run _run_gen --regenerate --provider github-actions \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 2 ]
  grep -qF 'unknown flag: --regenerate' <<< "$output"
}

@test "default mode: --project-slice gives exact unknown-flag error" {
  run _run_gen --project-slice svc --provider github-actions \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 2 ]
  grep -qF 'unknown flag: --project-slice' <<< "$output"
}

@test "default mode: --required-checks-stdin gives unknown-flag error" {
  run _run_gen --required-checks-stdin --provider github-actions \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 2 ]
  grep -qF 'unknown flag: --required-checks-stdin' <<< "$output"
}

@test "default mode: multi-stack writes workflows and engine scripts" {
  _plant_config "$(_multi_stack_config)"
  run _run_gen --provider github-actions \
    --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml" \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]
  [ -f "$SCRATCH_ROOT/.github/workflows/selective-tests.yml" ]
  [ -f "$SCRATCH_ROOT/.github/workflows/gaia-release.yml" ]
  [ -f "$SCRATCH_ROOT/.gaia/ci-scripts/MANIFEST.sha256" ]
  [ -f "$SCRATCH_ROOT/.gaia/ci-scripts/selective-test-driver.sh" ]
}

@test "default mode: single-stack writes gaia-pre-merge.yml" {
  _plant_config "$(_single_stack_config)"
  run _run_gen --provider github-actions \
    --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml" \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]
  [ -f "$SCRATCH_ROOT/.github/workflows/gaia-pre-merge.yml" ]
}

# ===========================================================================
# Docs-only: file creation (only ci-setup.md, nothing else)
# ===========================================================================

@test "docs-only: multi-stack config writes exactly one file" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  # Plant a pre-existing file under .gaia/ci-scripts to prove it is untouched.
  mkdir -p "$SCRATCH_ROOT/.gaia/ci-scripts"
  printf 'sentinel\n' > "$SCRATCH_ROOT/.gaia/ci-scripts/MANIFEST.sha256"
  # Copy workflows into the project root for combined-root mode.
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"

  # Exactly one added file: the precise ci-setup.md path.
  local _added
  _added="$(_snap_added "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt")"
  local _count
  _count="$(printf '%s\n' "$_added" | grep -c '.' || true)"
  [ "$_count" -eq 1 ]
  grep -qF '.gaia/artifacts/test-artifacts/ci-setup.md' <<< "$_added"

  # No files modified or removed.
  local _removed
  _removed="$(_snap_removed "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt")"
  [ -z "$_removed" ]
}

@test "docs-only: single-stack config writes exactly one file" {
  _plant_config "$(_single_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.gaia/ci-scripts"
  printf 'sentinel\n' > "$SCRATCH_ROOT/.gaia/ci-scripts/MANIFEST.sha256"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"

  local _added
  _added="$(_snap_added "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt")"
  local _count
  _count="$(printf '%s\n' "$_added" | grep -c '.' || true)"
  [ "$_count" -eq 1 ]
  grep -qF '.gaia/artifacts/test-artifacts/ci-setup.md' <<< "$_added"

  local _removed
  _removed="$(_snap_removed "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt")"
  [ -z "$_removed" ]
}

@test "docs-only: repo-root separate from project-root" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-proj-before.txt"
  _snap "$SCRATCH_REPO" > "$TEST_TMP/snap-repo-before.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-proj-after.txt"
  _snap "$SCRATCH_REPO" > "$TEST_TMP/snap-repo-after.txt"

  # Exactly one added file under project root at the precise path.
  local _added
  _added="$(_snap_added "$TEST_TMP/snap-proj-before.txt" "$TEST_TMP/snap-proj-after.txt")"
  local _count
  _count="$(printf '%s\n' "$_added" | grep -c '.' || true)"
  [ "$_count" -eq 1 ]
  grep -qF '.gaia/artifacts/test-artifacts/ci-setup.md' <<< "$_added"

  # Repo root is completely unchanged.
  diff "$TEST_TMP/snap-repo-before.txt" "$TEST_TMP/snap-repo-after.txt"
}

@test "docs-only: output file exists and is non-empty" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  [ -s "$(_art)" ]
}

@test "docs-only: no temp files left behind" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  local _temps
  _temps="$(find "$SCRATCH_ROOT" -type f -name 'ci-setup.md.*' -print || true)"
  [ -z "$_temps" ]
}

# ===========================================================================
# Docs-only: content correctness
# ===========================================================================

@test "docs-only: blocking check is marked blocking on its branch" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  printf 'lint\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_status"
  grep -qF 'staging' <<< "$_status"
  if grep -qF 'non-blocking' <<< "$_status"; then false; fi
}

@test "docs-only: non-required job is marked non-blocking" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  printf 'lint\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field "$(_art)" "build" 4)"
  [ "$_status" = "non-blocking" ]
}

@test "docs-only: unknown required checks marks all jobs unknown" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _s1 _s2
  _s1="$(_row_field "$(_art)" "lint" 4)"
  _s2="$(_row_field "$(_art)" "build" 4)"
  [ "$_s1" = "unknown" ]
  [ "$_s2" = "unknown" ]
}

@test "docs-only: empty source file means unknown not none" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  : > "$TEST_TMP/empty-checks.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/empty-checks.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'unknown' <<< "$_status"
  if [ "$_status" = "non-blocking" ]; then false; fi
}

@test "docs-only: missing source file means unknown with warning" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/no-such-file.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'unknown' <<< "$_status"
  if [ "$_status" = "non-blocking" ]; then false; fi
  # Warning on stderr (merged into output).
  grep -qi 'warn' <<< "$output"
}

@test "docs-only: explicit none means non-blocking" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=none"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field "$(_art)" "lint" 4)"
  [ "$_status" = "non-blocking" ]
}

@test "docs-only: two branches, one known one empty" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  printf 'lint\n' > "$TEST_TMP/required-staging.txt"
  : > "$TEST_TMP/empty-main.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt" \
    --required-checks "main=$TEST_TMP/empty-main.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # "build" is not required on staging, but main is unknown (empty).
  # It must NOT read plain "non-blocking".
  local _build_status
  _build_status="$(_row_field "$(_art)" "build" 4)"
  if [ "$_build_status" = "non-blocking" ]; then false; fi
  grep -qF 'unknown' <<< "$_build_status"
}

@test "docs-only: static matrix job names are expanded (row-level)" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "matrix.yml" "$(cat <<'YAMLEOF'
name: sharded
on:
  pull_request:
    branches: [staging]
jobs:
  shard:
    name: shard-${{ matrix.id }}
    runs-on: ubuntu-latest
    strategy:
      matrix:
        id: [1, 2, 3]
    steps:
      - run: echo shard
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Each expanded name has its own row with the right job id.
  local _id1 _id2 _id3
  _id1="$(_row_field "$(_art)" "shard-1" 3)"
  _id2="$(_row_field "$(_art)" "shard-2" 3)"
  _id3="$(_row_field "$(_art)" "shard-3" 3)"
  [ "$_id1" = "shard" ]
  [ "$_id2" = "shard" ]
  [ "$_id3" = "shard" ]
}

@test "docs-only: multi-dimension matrix cross product (row-level)" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "multi-dim.yml" "$(cat <<'YAMLEOF'
name: multi-dim
on:
  pull_request:
    branches: [staging]
jobs:
  verify:
    name: verify (${{ matrix.os }}, ${{ matrix.node }})
    runs-on: ubuntu-latest
    strategy:
      matrix:
        os: [linux, mac]
        node: [18, 20]
    steps:
      - run: echo verify
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # 2 x 2 = 4 rows, each with job id "verify".
  local _r
  for _r in "verify (linux, 18)" "verify (linux, 20)" \
            "verify (mac, 18)" "verify (mac, 20)"; do
    local _jid
    _jid="$(_row_field "$(_art)" "$_r" 3)"
    [ "$_jid" = "verify" ]
  done
}

@test "docs-only: matrix job without expression gets suffix form (row-level)" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "suffix.yml" "$(cat <<'YAMLEOF'
name: suffix-test
on:
  pull_request:
    branches: [staging]
jobs:
  verify:
    name: verify
    runs-on: ubuntu-latest
    strategy:
      matrix:
        version: [1, 2]
    steps:
      - run: echo verify
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # No expression in name: GitHub appends " (value)" suffix.
  local _j1 _j2
  _j1="$(_row_field "$(_art)" "verify (1)" 3)"
  _j2="$(_row_field "$(_art)" "verify (2)" 3)"
  [ "$_j1" = "verify" ]
  [ "$_j2" = "verify" ]
}

@test "docs-only: include-exclude matrix resolves or treated as dynamic" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "incl-excl.yml" "$(cat <<'YAMLEOF'
name: incl-excl
on:
  pull_request:
    branches: [staging]
jobs:
  combo:
    name: combo-${{ matrix.os }}-${{ matrix.ver }}
    runs-on: ubuntu-latest
    strategy:
      matrix:
        os: [linux, mac]
        ver: [1, 2]
        exclude:
          - os: mac
            ver: 1
        include:
          - os: win
            ver: 3
    steps:
      - run: echo combo
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Either the exact names are present (linux-1, linux-2, mac-2, win-3)
  # or the matrix is treated as dynamic (never a wrong expansion).
  # Must NOT contain mac-1 (it is excluded).
  if grep -qF 'combo-mac-1' "$(_art)"; then false; fi
}

@test "docs-only: secrets listed by name only, values never leak (row-level)" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "secrets-wf.yml" "$(cat <<'YAMLEOF'
name: deploy-pipeline
on:
  pull_request:
    branches: [staging]
jobs:
  deploy:
    name: deploy
    runs-on: ubuntu-latest
    env:
      SECRET_VAL: secretvalue42
    steps:
      - uses: actions/deploy-action
        with:
          token: ${{ secrets.MY_TOKEN }}
          password: plantedvalue99
      - run: echo ${{ secrets.DB_PASSWORD }}
        env:
          CRED: ${{ secrets.API_SECRET }}
          HIDDEN: hiddenvalue77
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Secret names appear in the Secrets Management table rows.
  grep -qF '| MY_TOKEN |' "$(_art)"
  grep -qF '| DB_PASSWORD |' "$(_art)"
  grep -qF '| API_SECRET |' "$(_art)"
  # Planted values in run, env, and with blocks must NOT appear anywhere.
  if grep -qF 'secretvalue42' "$(_art)"; then false; fi
  if grep -qF 'plantedvalue99' "$(_art)"; then false; fi
  if grep -qF 'hiddenvalue77' "$(_art)"; then false; fi
}

@test "docs-only: secrets bracket and double-quote forms (row-level)" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "bracket-secrets.yml" "$(cat <<'YAMLEOF'
name: bracket-test
on:
  pull_request:
    branches: [staging]
jobs:
  check:
    name: check
    runs-on: ubuntu-latest
    steps:
      - uses: actions/some-action
        with:
          foo: ${{ secrets['FOO_KEY'] }}
          bar: ${{ secrets["BAR_KEY"] }}
          baz: ${{ secrets[ 'BAZ_KEY' ] }}
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF '| FOO_KEY |' "$(_art)"
  grep -qF '| BAR_KEY |' "$(_art)"
  grep -qF '| BAZ_KEY |' "$(_art)"
}

@test "docs-only: malformed workflow listed as unknown" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "good.yml" "$(_simple_workflow)"
  _plant_workflow "broken.yml" 'this is not: [valid: yaml: {{'

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'broken.yml' "$(_art)"
  grep -q 'unknown.*parse' "$(_art)"
  grep -qF 'ci' "$(_art)"
}

@test "docs-only: required check with no matching job is listed" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  printf 'nonexistent-check\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'nonexistent-check' "$(_art)"
  grep -q 'no matching job' "$(_art)"
}

@test "docs-only: duplicate check name, both blocking when required" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "real.yml" "$(cat <<'YAMLEOF'
name: ci-real
on:
  pull_request:
    branches: [staging]
jobs:
  my-gate:
    name: my-gate
    runs-on: ubuntu-latest
    steps:
      - run: echo real
YAMLEOF
)"
  _plant_workflow "shim.yml" "$(cat <<'YAMLEOF'
name: ci-shim
on:
  pull_request:
    branches: [staging]
jobs:
  my-gate:
    name: my-gate
    runs-on: ubuntu-latest
    steps:
      - run: echo shim
YAMLEOF
)"
  printf 'my-gate\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'ci-real' "$(_art)"
  grep -qF 'ci-shim' "$(_art)"
  # At least two rows with the check name, both blocking.
  local _n
  _n="$(_count_rows "$(_art)" "my-gate")"
  [ "$_n" -ge 2 ]
  # Every row for my-gate must contain "blocking" and not "non-blocking".
  local _all_blocking=true
  while IFS= read -r _line; do
    if grep -qF 'non-blocking' <<< "$_line"; then _all_blocking=false; fi
    if ! grep -qF 'blocking' <<< "$_line"; then _all_blocking=false; fi
  done < <(grep -F '| my-gate |' "$(_art)")
  [ "$_all_blocking" = "true" ]
}

@test "docs-only: finalize.sh passes on generated document" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # finalize.sh needs checkpoint and lifecycle infrastructure.
  mkdir -p "$SCRATCH_ROOT/.gaia/memory/checkpoints"
  export CI_SETUP_ARTIFACT="$(_art)"
  export CHECKPOINT_PATH="$SCRATCH_ROOT/.gaia/memory/checkpoints"
  export LIFECYCLE_EVENTS_LOG="$SCRATCH_ROOT/.gaia/memory/lifecycle-events.ndjson"
  run bash -c "'$FINALIZE' 2>&1"
  [ "$status" -eq 0 ]
}

@test "docs-only: missing yq refuses with clear message" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _safedir
  _safedir="$(_build_safe_path)"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run env PATH="$_safedir" "$GENERATOR" --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" 2>&1
  [ "$status" -eq 1 ]
  grep -qF 'yq' <<< "$output"

  # Nothing was written.
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only: Python yq is refused" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  # Build a safe PATH and plant a fake yq that reports Python version.
  local _safedir
  _safedir="$(_build_safe_path)"
  cat > "$_safedir/yq" <<'FAKEYQ'
#!/bin/sh
if [ "$1" = "--version" ]; then
  echo "yq 3.2.3"
  exit 0
fi
exit 1
FAKEYQ
  chmod +x "$_safedir/yq"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run env PATH="$_safedir" "$GENERATOR" --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" 2>&1
  [ "$status" -eq 1 ]
  grep -qF 'yq' <<< "$output"

  # Nothing was written.
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only: repo-root without .github/workflows refuses" {
  _plant_config "$(_multi_stack_config)"
  local _bare="$TEST_TMP/bare-repo"
  mkdir -p "$_bare"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$_bare"
  [ "$status" -ne 0 ]
  grep -qi 'workflow' <<< "$output"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only: empty workflows directory refuses" {
  _plant_config "$(_multi_stack_config)"
  local _empty_wf="$TEST_TMP/empty-wf-repo"
  mkdir -p "$_empty_wf/.github/workflows"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$_empty_wf"
  [ "$status" -ne 0 ]
  # The error must mention workflows or the empty directory, not just
  # "unknown flag" (which would pass trivially in the RED phase).
  grep -qiE 'workflow|no .yml' <<< "$output"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only: dynamic matrix with literal text, blocking by pattern" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dyn-lit.yml" "$(cat <<'YAMLEOF'
name: dyn-literal
on:
  pull_request:
    branches: [staging]
jobs:
  run-tests:
    name: run-tests (${{ matrix.stack }})
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - run: echo run
YAMLEOF
)"
  printf 'run-tests (core)\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field_by_jobid "$(_art)" "run-tests" 4)"
  grep -qF 'blocking' <<< "$_status"
  grep -q 'pattern' <<< "$_status"
  if grep -qF 'non-blocking' <<< "$_status"; then false; fi
}

@test "docs-only: dynamic matrix with literal text, unrelated name not blocking" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dyn-lit2.yml" "$(cat <<'YAMLEOF'
name: dyn-literal2
on:
  pull_request:
    branches: [staging]
jobs:
  run-tests:
    name: run-tests (${{ matrix.stack }})
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - run: echo run
YAMLEOF
)"
  # An unrelated required name that does not match the template.
  printf 'completely-unrelated-check\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field_by_jobid "$(_art)" "run-tests" 4)"
  if grep -qF 'blocking' <<< "$_status"; then
    if grep -qF 'non-blocking' <<< "$_status"; then true; else false; fi
  fi
}

@test "docs-only: reusable workflow with secrets inherit" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "caller.yml" "$(cat <<'YAMLEOF'
name: caller
on:
  pull_request:
    branches: [staging]
jobs:
  called-job:
    uses: ./.github/workflows/reusable.yml
    secrets: inherit
YAMLEOF
)"
  printf 'caller / inner-gate\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Inner check names are unknown.
  grep -q 'unknown' "$(_art)"
  # The required name with the caller prefix is attributed to this job.
  grep -qF 'caller / inner-gate' "$(_art)"
  # secrets: inherit means names are unknown (inherited).
  grep -q 'unknown.*inherit' "$(_art)"
}

@test "docs-only: job name containing pipe is escaped" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "pipe-name.yml" "$(cat <<'YAMLEOF'
name: pipe-test
on:
  pull_request:
    branches: [staging]
jobs:
  my-job:
    name: "lint | test"
    runs-on: ubuntu-latest
    steps:
      - run: echo pipe
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # The escaped name appears in the document.
  grep -qF 'lint \| test' "$(_art)"
  # Verify the job id "my-job" is in the Job ID column (3rd pipe-delimited
  # field) of the row containing the escaped name.  If the pipe were
  # unescaped, my-job would shift to a wrong column.
  local _row _jid_col
  _row="$(grep -F 'my-job' "$(_art)" | grep -F 'lint' | head -1)"
  [ -n "$_row" ]
  # The row must contain the escaped form, not the raw pipe.
  grep -qF '\|' <<< "$_row"
}

@test "docs-only: pure-expression name template is unknown" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dynamic.yml" "$(cat <<'YAMLEOF'
name: dynamic
on:
  pull_request:
    branches: [staging]
jobs:
  run-dynamic:
    name: ${{ matrix.name }}
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - run: echo dynamic
YAMLEOF
)"
  printf 'some-check\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field_by_jobid "$(_art)" "run-dynamic" 4)"
  grep -qF 'unknown' <<< "$_status"
  if grep -qF 'blocking' <<< "$_status"; then
    if grep -qF 'non-blocking' <<< "$_status"; then false; fi
    false
  fi
}

@test "docs-only: exact match wins over wildcard template" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "exact-and-wild.yml" "$(cat <<'YAMLEOF'
name: exact-and-wild
on:
  pull_request:
    branches: [staging]
jobs:
  lint:
    name: lint
    runs-on: ubuntu-latest
    steps:
      - run: echo lint
  all-checks:
    name: ${{ matrix.check }}
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.checks) }}
    steps:
      - run: echo check
YAMLEOF
)"
  printf 'lint\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_lint_status"
  if grep -qF 'non-blocking' <<< "$_lint_status"; then false; fi

  local _wild_status
  _wild_status="$(_row_field_by_jobid "$(_art)" "all-checks" 4)"
  [ "$_wild_status" = "non-blocking" ]
}

@test "docs-only: required-checks-stdin reads multi-branch input" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run bash -c "printf 'staging\tlint\nmain\tbuild\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' \
        --repo-root '$SCRATCH_REPO' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _lint_status _build_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_lint_status"
  grep -qF 'staging' <<< "$_lint_status"

  _build_status="$(_row_field "$(_art)" "build" 4)"
  grep -qF 'blocking' <<< "$_build_status"
  grep -qF 'main' <<< "$_build_status"
}

@test "docs-only: single branch via required-checks with stdin source" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run bash -c "printf 'lint\n' \
    | '$GENERATOR' --docs-only \
        --required-checks 'staging=-' \
        --project-root '$SCRATCH_ROOT' \
        --repo-root '$SCRATCH_REPO' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_lint_status"
  grep -qF 'staging' <<< "$_lint_status"
}

# ===========================================================================
# Docs-only: flag conflicts
# ===========================================================================

@test "docs-only with --regenerate refuses naming the conflict" {
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  # Order 1.
  run _run_gen --docs-only --regenerate \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
  grep -qF 'mutually exclusive' <<< "$output"
  grep -qF -- '--docs-only' <<< "$output"
  grep -qF -- '--regenerate' <<< "$output"

  # Order 2.
  run _run_gen --regenerate --docs-only \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
  grep -qF 'mutually exclusive' <<< "$output"

  # Nothing was written in either order.
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only with --project-slice refuses naming the conflict" {
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  # Order 1.
  run _run_gen --docs-only --project-slice svc \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
  grep -qF 'mutually exclusive' <<< "$output"
  grep -qF -- '--docs-only' <<< "$output"
  grep -qF -- '--project-slice' <<< "$output"

  # Order 2.
  run _run_gen --project-slice svc --docs-only \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
  grep -qF 'mutually exclusive' <<< "$output"

  # Nothing was written.
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only: --required-checks-stdin with branch=- refuses" {
  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-before.txt"

  run _run_gen --docs-only \
    --required-checks "staging=-" \
    --required-checks-stdin \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -ne 0 ]
  grep -qF 'stdin' <<< "$output"

  _snap "$SCRATCH_ROOT" > "$TEST_TMP/snap-after.txt"
  diff "$TEST_TMP/snap-before.txt" "$TEST_TMP/snap-after.txt"
}

@test "docs-only: --required-checks-stdin between other args works" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run bash -c "printf 'staging\tlint\n' \
    | '$GENERATOR' --docs-only \
        --project-root '$SCRATCH_ROOT' \
        --required-checks-stdin \
        --repo-root '$SCRATCH_REPO' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Assert the resulting status shows lint as blocking on staging.
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_lint_status"
  grep -qF 'staging' <<< "$_lint_status"
}

# ===========================================================================
# Edge cases and regressions
# ===========================================================================

@test "default mode: --provider with no value exits non-zero within 5 seconds" {
  "$GENERATOR" --provider > "$TEST_TMP/out.txt" 2>&1 &
  local _pid=$!
  local _i=0
  while kill -0 "$_pid" 2>/dev/null; do
    _i=$((_i + 1))
    if [ "$_i" -gt 10 ]; then
      kill "$_pid" 2>/dev/null || true
      wait "$_pid" 2>/dev/null || true
      return 1
    fi
    sleep 0.5
  done
  local _rc=0
  wait "$_pid" || _rc=$?
  [ "$_rc" -ne 0 ]
}

@test "docs-only: matrix values with slash and ampersand render correctly" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "special-matrix.yml" "$(cat <<'YAMLEOF'
name: special-chars
on:
  pull_request:
    branches: [staging]
jobs:
  test-job:
    name: test (${{ matrix.suite }})
    runs-on: ubuntu-latest
    strategy:
      matrix:
        suite: ["unit/fast", "e2e&slow"]
    steps:
      - run: echo test
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'unit/fast' "$(_art)"
  grep -qF 'e2e&slow' "$(_art)"
}

@test "docs-only: paths with spaces in project-root and repo-root work" {
  local _spaced_repo="$TEST_TMP/my repo"
  local _spaced_proj="$TEST_TMP/my project"
  mkdir -p "$_spaced_repo/.github/workflows"
  mkdir -p "$_spaced_proj/.gaia/artifacts/test-artifacts"
  mkdir -p "$_spaced_proj/.gaia/config"
  printf '%s\n' "$(_simple_workflow)" > "$_spaced_repo/.github/workflows/ci.yml"
  printf '%s\n' "$(_multi_stack_config)" > "$_spaced_proj/.gaia/config/project-config.yaml"

  run "$GENERATOR" --docs-only \
    --project-root "$_spaced_proj" \
    --repo-root "$_spaced_repo" 2>&1
  [ "$status" -eq 0 ]
  [ -f "$_spaced_proj/.gaia/artifacts/test-artifacts/ci-setup.md" ]
}

@test "docs-only: no temp files leaked in TMPDIR after success" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  local _before
  _before="$(find "$SCRATCH_TMPDIR" -type f 2>/dev/null | wc -l | tr -d ' ')"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]

  local _after
  _after="$(find "$SCRATCH_TMPDIR" -type f 2>/dev/null | wc -l | tr -d ' ')"
  [ "$_after" -eq "$_before" ]
}

@test "docs-only: required check name containing pipe is not corrupted" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(cat <<'YAMLEOF'
name: ci
on:
  pull_request:
    branches: [staging]
jobs:
  lint:
    name: lint
    runs-on: ubuntu-latest
    steps:
      - run: echo lint
  build:
    name: build
    runs-on: ubuntu-latest
    steps:
      - run: echo build
YAMLEOF
)"
  printf 'lint\nalpha|beta\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _build_status
  _build_status="$(_row_field "$(_art)" "build" 4)"
  [ "$_build_status" = "non-blocking" ]
  grep -q 'no matching job' "$(_art)"
}

@test "docs-only with --project-slice as final argument refuses with conflict message" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  "$GENERATOR" --docs-only --project-root "$SCRATCH_ROOT" --project-slice \
    > "$TEST_TMP/out.txt" 2>&1 &
  local _pid=$!
  local _i=0
  while kill -0 "$_pid" 2>/dev/null; do
    _i=$((_i + 1))
    if [ "$_i" -gt 10 ]; then
      kill "$_pid" 2>/dev/null || true
      wait "$_pid" 2>/dev/null || true
      return 1
    fi
    sleep 0.5
  done
  local _rc=0
  wait "$_pid" || _rc=$?
  [ "$_rc" -ne 0 ]
  grep -qF 'mutually exclusive' < "$TEST_TMP/out.txt"
}

@test "docs-only: reusable workflow prefix uses caller job name not workflow name" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "my-caller.yml" "$(cat <<'YAMLEOF'
name: my-caller-workflow
on:
  pull_request:
    branches: [staging]
jobs:
  actual-job-name:
    uses: ./.github/workflows/reusable.yml
YAMLEOF
)"
  printf 'actual-job-name / inner-check\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field_by_jobid "$(_art)" "actual-job-name" 4)"
  grep -qF 'blocking' <<< "$_status"
}

@test "docs-only: dynamic matrix without name expression gets suffix form" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dyn-plain.yml" "$(cat <<'YAMLEOF'
name: dyn-plain
on:
  pull_request:
    branches: [staging]
jobs:
  verify:
    name: verify
    runs-on: ubuntu-latest
    strategy:
      matrix:
        os: [linux, mac]
        include:
          - os: win
    steps:
      - run: echo verify
YAMLEOF
)"
  printf 'verify (linux)\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _jid
  _jid="$(_row_field "$(_art)" "verify" 3)"
  if [ -n "$_jid" ]; then return 1; fi
}

@test "docs-only: name with non-matrix expression is a template" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ref-name.yml" "$(cat <<'YAMLEOF'
name: ref-build
on:
  pull_request:
    branches: [staging]
jobs:
  build:
    name: build-${{ github.ref_name }}
    runs-on: ubuntu-latest
    steps:
      - run: echo build
YAMLEOF
)"
  printf 'build-staging\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _status
  _status="$(_row_field_by_jobid "$(_art)" "build" 4)"
  grep -qF 'blocking' <<< "$_status"
  grep -q 'pattern' <<< "$_status"
}

@test "docs-only: exact match wins regardless of file order" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "aaa-template.yml" "$(cat <<'YAMLEOF'
name: aaa-template
on:
  pull_request:
    branches: [staging]
jobs:
  all-checks:
    name: ${{ matrix.check }}
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.checks) }}
    steps:
      - run: echo check
YAMLEOF
)"
  _plant_workflow "zzz-exact.yml" "$(cat <<'YAMLEOF'
name: zzz-exact
on:
  pull_request:
    branches: [staging]
jobs:
  lint:
    name: lint
    runs-on: ubuntu-latest
    steps:
      - run: echo lint
YAMLEOF
)"
  printf 'lint\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_lint_status"
  if grep -qF 'non-blocking' <<< "$_lint_status"; then return 1; fi

  local _all_status
  _all_status="$(_row_field_by_jobid "$(_art)" "all-checks" 4)"
  [ "$_all_status" = "non-blocking" ]
}

@test "docs-only: dynamic matrix row says check names unknown until run" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dynamic-explicit.yml" "$(cat <<'YAMLEOF'
name: dynamic-explicit
on:
  pull_request:
    branches: [staging]
jobs:
  run-tests:
    name: run-tests (${{ matrix.stack }})
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - run: echo run
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qi 'check names.*unknown.*run\|unknown.*until.*run' "$(_art)"
}

@test "docs-only: per-branch status mentions each known branch" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=$TEST_TMP/required-staging.txt" \
    --required-checks "main=none"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'staging' <<< "$_lint_status"
  grep -qF 'main' <<< "$_lint_status"
}

@test "docs-only: all trigger event types listed" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "all-triggers.yml" "$(cat <<'YAMLEOF'
name: all-triggers
on:
  push:
    branches: [main]
    tags: ["v*"]
  pull_request:
  workflow_call:
  merge_group:
jobs:
  test:
    name: test
    runs-on: ubuntu-latest
    steps:
      - run: echo test
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'push' "$(_art)"
  grep -qF 'pull_request' "$(_art)"
  grep -qF 'workflow_call' "$(_art)"
  grep -qF 'merge_group' "$(_art)"
}

@test "docs-only: environment mapping shows name only not url" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "env-map.yml" "$(cat <<'YAMLEOF'
name: env-map
on:
  pull_request:
    branches: [staging]
jobs:
  deploy:
    name: deploy
    runs-on: ubuntu-latest
    environment:
      name: production
      url: https://example.com
    steps:
      - run: echo deploy
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'production' "$(_art)"
  if grep -qF 'https://example.com' "$(_art)"; then return 1; fi
}

@test "docs-only: promotion chain lists all entries not just first and last" {
  _plant_config "$(cat <<'YAMLEOF'
stacks:
  - name: frontend
    language: node
    paths: ["src/**"]
  - name: backend
    language: python
    paths: ["api/**"]
ci_cd:
  promotion_chain:
    - id: dev
      branch: develop
    - id: qa
      branch: qa-branch
    - id: staging
      branch: staging
    - id: production
      branch: main
YAMLEOF
)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'qa-branch' "$(_art)"
}

@test "docs-only: stage kind does not false-match on runner in name" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "runner-match.yml" "$(cat <<'YAMLEOF'
name: runner-match
on:
  pull_request:
    branches: [staging]
jobs:
  deploy:
    name: deploy
    runs-on: ubuntu-latest
    strategy:
      matrix:
        runner: [ubuntu-latest, macos-latest]
    steps:
      - run: echo deploy
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _test_row
  _test_row="$(awk -F'|' '{ gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); if ($2 == "test") print }' "$(_art)")"
  if grep -qF 'deploy' <<< "$_test_row"; then return 1; fi
}

@test "docs-only: secrets.txt in a run body is not listed as a secret" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "false-secret.yml" "$(cat <<'YAMLEOF'
name: false-secret
on:
  pull_request:
    branches: [staging]
jobs:
  check:
    name: check
    runs-on: ubuntu-latest
    steps:
      - run: cat secrets.txt
      - run: echo ${{ secrets.REAL_TOKEN }}
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'REAL_TOKEN' "$(_art)"
  if grep -q '| txt |' "$(_art)"; then return 1; fi
}

@test "docs-only: required-checks input strips carriage returns" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\r\nbuild\r\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_lint_status"
}

@test "docs-only: provider other than github-actions refuses" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run _run_gen --docs-only --provider gitlab-ci \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
}

@test "docs-only: static matrix row shows resolved runner value" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "runner-matrix.yml" "$(cat <<'YAMLEOF'
name: runner-matrix
on:
  pull_request:
    branches: [staging]
jobs:
  test:
    name: test-${{ matrix.os }}
    runs-on: ${{ matrix.os }}
    strategy:
      matrix:
        os: [ubuntu-latest, macos-latest]
    steps:
      - run: echo test
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _r1 _r2
  _r1="$(_row_field "$(_art)" "test-ubuntu-latest" 5)"
  _r2="$(_row_field "$(_art)" "test-macos-latest" 5)"
  [ "$_r1" = "ubuntu-latest" ]
  [ "$_r2" = "macos-latest" ]
}

@test "docs-only: missing jq refuses with clear message" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  local _safedir
  _safedir="$(_build_safe_path)"
  local _yq_path
  _yq_path="$(command -v yq 2>/dev/null || true)"
  if [ -n "$_yq_path" ]; then ln -sf "$_yq_path" "$_safedir/yq"; fi

  run env PATH="$_safedir" "$GENERATOR" --docs-only \
    --project-root "$SCRATCH_ROOT" 2>&1
  [ "$status" -eq 1 ]
  grep -qF 'jq' <<< "$output"
}

@test "docs-only: --required-checks without equals sign refuses" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run _run_gen --docs-only \
    --required-checks "staging" \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
}

# ===========================================================================
# Additional edge cases
# ===========================================================================

# --- stdin multi-name per branch ---------------------------------------------

@test "stdin: multiple names per branch are all kept" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(cat <<'YAMLEOF'
name: ci
on:
  pull_request:
    branches: [main, staging]
jobs:
  lint:
    name: lint
    runs-on: ubuntu-latest
    steps:
      - run: echo lint
  build:
    name: build
    runs-on: ubuntu-latest
    steps:
      - run: echo build
  deploy:
    name: deploy
    runs-on: ubuntu-latest
    steps:
      - run: echo deploy
YAMLEOF
)"

  run bash -c "printf 'staging\tlint\nstaging\tbuild\nmain\tlint\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' \
        --repo-root '$SCRATCH_REPO' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # build is the second staging name: status must contain "blocking (staging"
  # preceded by a word boundary (not "non-blocking").
  local _bs
  _bs="$(_row_field "$(_art)" "build" 4)"
  # Remove all "non-blocking" occurrences, then check for "blocking".
  local _bs_stripped
  _bs_stripped="$(printf '%s' "$_bs" | sed 's/non-blocking//g')"
  grep -qF 'blocking' <<< "$_bs_stripped"
  # deploy is not required anywhere: must NOT have "blocking" after removing "non-blocking".
  local _ds
  _ds="$(_row_field "$(_art)" "deploy" 4)"
  local _ds_stripped
  _ds_stripped="$(printf '%s' "$_ds" | sed 's/non-blocking//g')"
  if grep -qF 'blocking' <<< "$_ds_stripped"; then return 1; fi
}

# --- space in required-checks source path ------------------------------------

@test "docs-only: space in required-checks source path works" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  local _dir="$TEST_TMP/my dir"
  mkdir -p "$_dir"
  printf 'lint\n' > "$_dir/checks.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=$_dir/checks.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -q 'blocking.*(staging' <<< "$_ls"
}

# --- same branch twice refuses -----------------------------------------------

@test "docs-only: same branch given twice refuses" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\n' > "$TEST_TMP/a.txt"
  printf 'build\n' > "$TEST_TMP/b.txt"

  run _run_gen --docs-only \
    --required-checks "staging=$TEST_TMP/a.txt" \
    --required-checks "staging=$TEST_TMP/b.txt" \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
}

@test "docs-only: same branch none and names refuses" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\n' > "$TEST_TMP/a.txt"

  run _run_gen --docs-only \
    --required-checks "staging=none" \
    --required-checks "staging=$TEST_TMP/a.txt" \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -ne 0 ]
}

# --- unmatched section excludes template-matched names -----------------------

@test "docs-only: template-matched name not in unmatched section" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dyn.yml" "$(cat <<'YAMLEOF'
name: dyn
on:
  pull_request:
    branches: [staging]
jobs:
  run-tests:
    name: run-tests (${{ matrix.stack }})
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - run: echo run
YAMLEOF
)"
  printf 'run-tests (core)\n' > "$TEST_TMP/req.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # "run-tests (core)" was matched by the template; must NOT appear unmatched.
  if grep -q 'run-tests (core).*no matching job' "$(_art)"; then return 1; fi
}

# --- plain-named dynamic matrix matches suffix-form -------------------------

@test "docs-only: plain-named dynamic matrix matches required suffix form" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dyn-plain2.yml" "$(cat <<'YAMLEOF'
name: dyn-plain2
on:
  pull_request:
    branches: [staging]
jobs:
  verify:
    name: verify
    runs-on: ubuntu-latest
    strategy:
      matrix:
        os: [linux, mac]
        include:
          - os: win
    steps:
      - run: echo verify
YAMLEOF
)"
  printf 'verify (linux)\n' > "$TEST_TMP/req.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _vs
  _vs="$(_row_field_by_jobid "$(_art)" "verify" 4)"
  grep -q 'blocking.*(staging' <<< "$_vs"
}

# --- template_match middle parts ---------------------------------------------

@test "docs-only: template match checks middle parts in order" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "mid.yml" "$(cat <<'YAMLEOF'
name: mid
on:
  pull_request:
    branches: [staging]
jobs:
  ab:
    name: a-${{ matrix.x }}-b-${{ matrix.y }}-c
    runs-on: ubuntu-latest
    strategy:
      matrix: ${{ fromJSON(needs.plan.outputs.m) }}
    steps:
      - run: echo mid
YAMLEOF
)"
  # a-1-c misses the middle "b" part.
  printf 'a-1-c\na-1-b-2-c\n' > "$TEST_TMP/req.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # a-1-b-2-c matches (all parts in order). a-1-c does not (missing -b- middle).
  grep -q 'a-1-b-2-c' "$(_art)"
  # a-1-c must be unmatched.
  grep -q 'a-1-c.*no matching job' "$(_art)"
}

# --- status names unknown branches specifically -----------------------------

@test "docs-only: status names the specific unknown branch" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\n' > "$TEST_TMP/req.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # No --required-checks for main: main is unknown.
  # Must NOT say "unknown (other branches)" but "unknown" with no main info.
  if grep -qF 'other branches' "$(_art)"; then return 1; fi
}

# --- matrix dimension with object values -> dynamic -------------------------

@test "docs-only: matrix with object values treated as dynamic" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "obj-matrix.yml" "$(cat <<'YAMLEOF'
name: obj-matrix
on:
  pull_request:
    branches: [staging]
jobs:
  obj-job:
    name: obj-job
    runs-on: ubuntu-latest
    strategy:
      matrix:
        cfg:
          - name: a
            flags: "-v"
          - name: b
            flags: "-q"
    steps:
      - run: echo obj
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Must NOT crash. The check name should include the "unknown until run" suffix.
  grep -q 'obj-job.*check names unknown until run' "$(_art)"
}

# --- secrets boundary matching -----------------------------------------------

@test "docs-only: mysecrets.x is not listed; spaced bracket is" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "sec-edge.yml" "$(cat <<'YAMLEOF'
name: sec-edge
on:
  pull_request:
    branches: [staging]
jobs:
  check:
    name: check
    runs-on: ubuntu-latest
    steps:
      - run: cat mysecrets.txt
      - uses: actions/act
        with:
          tok: ${{ secrets[ 'SPACED_KEY' ] }}
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'SPACED_KEY' "$(_art)"
  if grep -q '| txt |' "$(_art)"; then return 1; fi
}

# --- refusal does not create .gaia directories -------------------------------

@test "docs-only: refusal when no workflows leaves no .gaia directory" {
  local _empty="$TEST_TMP/empty-proj"
  mkdir -p "$_empty"

  _snap "$_empty" > "$TEST_TMP/snap-before.txt" 2>/dev/null || true

  run _run_gen --docs-only \
    --project-root "$_empty" \
    --repo-root "$_empty"
  [ "$status" -ne 0 ]

  # No new directories or files created.
  local _dirs_after
  _dirs_after="$(find "$_empty" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
  [ "$_dirs_after" -eq 0 ]
}

# --- EXIT trap cleans up temp files on failure -------------------------------

@test "docs-only: EXIT trap cleans up temp files on failure" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  # Make jq fail mid-run so the EXIT trap fires.
  local _safedir="$TEST_TMP/fail-bin"
  mkdir -p "$_safedir"
  local _tool
  for _tool in bash env cat awk sed grep find sort cut printf mkdir \
               mktemp mv rm cp chmod wc diff head tail tr tee shasum \
               dirname basename pwd test yq umask; do
    local _p
    _p="$(command -v "$_tool" 2>/dev/null || true)"
    [ -n "$_p" ] && [ -f "$_p" ] && ln -sf "$_p" "$_safedir/$_tool" 2>/dev/null || true
  done
  # Fake jq that fails on the final rendering pipeline (--argjson).
  cat > "$_safedir/jq" <<'FAKEJQ'
#!/bin/sh
# Allow jq -c (workflow annotation) but fail on the final -s --argjson.
case "$*" in
  *--argjson*rc*) exit 1 ;;
  *) exec /usr/bin/jq "$@" ;;
esac
FAKEJQ
  chmod +x "$_safedir/jq"

  run env PATH="$_safedir" "$GENERATOR" --docs-only \
    --project-root "$SCRATCH_ROOT" 2>&1
  [ "$status" -ne 0 ]

  # EXIT trap should have cleaned up temp files.
  local _temps
  _temps="$(find "$SCRATCH_ROOT/.gaia/artifacts/test-artifacts" -name 'ci-setup.md.*' -type f 2>/dev/null || true)"
  [ -z "$_temps" ]
}

# --- file mode follows umask -------------------------------------------------

@test "docs-only: file mode follows umask not hardcoded" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run bash -c "umask 027; '$GENERATOR' --docs-only --project-root '$SCRATCH_ROOT' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Extract permission string from ls -l (e.g. "-rw-r-----" -> 640).
  local _ls_perm
  _ls_perm="$(ls -l "$(_art)" | awk '{print $1}')"
  # umask 027 -> file rw-r----- (640), not rw-r--r-- (644) or rw------- (600).
  [ "$_ls_perm" = "-rw-r-----" ]
}

# --- staging/production whole-word match -------------------------------------

@test "docs-only: promotion chain staging and production match by id or name" {
  _plant_config "$(cat <<'YAMLEOF'
stacks:
  - name: a
    language: node
    paths: ["a/**"]
  - name: b
    language: python
    paths: ["b/**"]
ci_cd:
  promotion_chain:
    - id: dev
      name: Development
      branch: develop
    - id: stage
      name: Staging
      branch: staging
    - id: prod
      name: Production
      branch: main
YAMLEOF
)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # "staging" line should show "staging" branch (matched via id "stage" or name "Staging").
  grep -q '^\- staging:.*staging' "$(_art)"
  # "production" line should show "main" branch (matched via id "prod" or name "Production").
  grep -q '^\- production:.*main' "$(_art)"
}

# --- --required-checks with unknown source -----------------------------------

@test "docs-only: --required-checks with unknown source" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run _run_gen --docs-only \
    --required-checks "staging=unknown" \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'unknown' <<< "$_ls"
  if [ "$_ls" = "non-blocking" ]; then return 1; fi
}

# ===========================================================================
# Secret and check-name edge cases
# ===========================================================================

@test "docs-only: expression mysecrets.X is not listed as a secret" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "nonsecret.yml" "$(cat <<'YAMLEOF'
name: nonsecret
on:
  pull_request:
    branches: [staging]
jobs:
  check:
    name: check
    runs-on: ubuntu-latest
    steps:
      - uses: actions/act
        with:
          tok: ${{ mysecrets.NOPE }}
          real: ${{ secrets.REAL_ONE }}
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'REAL_ONE' "$(_art)"
  if grep -qF '| NOPE |' "$(_art)"; then return 1; fi
}

@test "docs-only: secrets bracket with space on one side only" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "onesided.yml" "$(cat <<'YAMLEOF'
name: onesided
on:
  pull_request:
    branches: [staging]
jobs:
  check:
    name: check
    runs-on: ubuntu-latest
    steps:
      - uses: actions/act
        with:
          a: ${{ secrets[ 'LEFT_ONLY'] }}
          b: ${{ secrets['RIGHT_ONLY' ] }}
YAMLEOF
)"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -qF 'LEFT_ONLY' "$(_art)"
  grep -qF 'RIGHT_ONLY' "$(_art)"
}

# --- --required-checks + --required-checks-stdin same branch -----------------

@test "docs-only: required-checks and stdin for same branch refuses" {
  local _empty_root="$TEST_TMP/overlap-proj"
  mkdir -p "$_empty_root"

  run bash -c "printf 'staging\tlint\n' \
    | '$GENERATOR' --docs-only \
        --required-checks 'staging=none' \
        --required-checks-stdin \
        --project-root '$_empty_root' 2>&1"
  [ "$status" -eq 2 ]
  # Nothing created under the root.
  local _count
  _count="$(find "$_empty_root" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
  [ "$_count" -eq 0 ]
}

@test "docs-only: required-checks unknown and stdin for same branch refuses" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run bash -c "printf 'staging\tlint\n' \
    | '$GENERATOR' --docs-only \
        --required-checks 'staging=unknown' \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' 2>&1"
  [ "$status" -eq 2 ]
}

# --- stdin bad lines ---------------------------------------------------------

@test "stdin: empty name makes branch unknown even with valid lines" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run bash -c "printf 'main\tlint\nmain\t\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'unknown' <<< "$_ls"
}

@test "stdin: all lines without TAB refuses" {
  local _empty_root="$TEST_TMP/empty-proj"
  mkdir -p "$_empty_root"

  run bash -c "printf 'nope\nalso_nope\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$_empty_root' 2>&1"
  [ "$status" -eq 2 ]
  # Nothing created under the root.
  local _count
  _count="$(find "$_empty_root" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
  [ "$_count" -eq 0 ]
}

@test "stdin: valid lines plus a line without TAB refuses" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run bash -c "printf 'staging\tlint\ngarbage\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' 2>&1"
  [ "$status" -eq 2 ]
  grep -qi 'branch.*TAB.*name\|TAB' <<< "$output"
}

# --- dynamic-plain non-blocking when no match on known branch ----------------

@test "docs-only: dynamic-plain non-blocking when no leftover match on known branch" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "dyn-plain3.yml" "$(cat <<'YAMLEOF'
name: dyn-plain3
on:
  pull_request:
    branches: [staging]
jobs:
  verify:
    name: verify
    runs-on: ubuntu-latest
    strategy:
      matrix:
        os: [linux, mac]
        include:
          - os: win
    steps:
      - run: echo verify
YAMLEOF
)"
  printf 'completely-different\n' > "$TEST_TMP/req.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _vs
  _vs="$(_row_field_by_jobid "$(_art)" "verify" 4)"
  [ "$_vs" = "non-blocking" ]
}

# --- all branches non-blocking collapses -------------------------------------

@test "docs-only: all branches non-blocking collapses to just non-blocking" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=none" \
    --required-checks "main=none"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  [ "$_ls" = "non-blocking" ]
}

# --- header line format with counts ------------------------------------------

@test "docs-only: header line shows per-branch summary with counts" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\nbuild\n' > "$TEST_TMP/req-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=$TEST_TMP/req-staging.txt" \
    --required-checks "main=none" \
    --required-checks "dev=unknown"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  grep -q 'staging (2 required checks)' "$(_art)"
  grep -q 'main (none required)' "$(_art)"
  grep -q 'dev (unknown)' "$(_art)"
}

@test "docs-only: header branch order matches input order" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"
  printf 'lint\n' > "$TEST_TMP/req-dev.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "dev=$TEST_TMP/req-dev.txt" \
    --required-checks "staging=none" \
    --required-checks "main=unknown"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # dev should appear before staging before main in the summary
  local _line
  _line="$(grep 'Required checks' "$(_art)")"
  local _dev_pos _stg_pos _main_pos
  _dev_pos="$(printf '%s' "$_line" | awk '{print index($0, "dev")}')"
  _stg_pos="$(printf '%s' "$_line" | awk '{print index($0, "staging")}')"
  _main_pos="$(printf '%s' "$_line" | awk '{print index($0, "main")}')"
  [ "$_dev_pos" -lt "$_stg_pos" ]
  [ "$_stg_pos" -lt "$_main_pos" ]
}

# --- SKILL.md GitHub block tests ---------------------------------------------

SKILL_MD="$BATS_TEST_DIRNAME/../skills/gaia-ci-setup/SKILL.md"

# _extract_gh_block -- extract the fenced bash block starting with the
# gh-required-checks-block marker from SKILL.md.
_extract_gh_block() {
  awk '
  /^# -- gh-required-checks-block --/ { found = 1; next }
  found && /^```/ { exit }
  found { print }
  ' "$SKILL_MD"
}

# _build_fake_gh DIR BIN -- create a fake gh that only allows GET and returns
# canned responses per endpoint.  The caller writes response files in DIR:
#   classic-<branch>.out   (stdout for classic endpoint, one name per line)
#   classic-<branch>.rc    (exit code, default 0)
#   classic-<branch>.err   (stderr text, default empty)
#   classic-<branch>.body  (JSON error body printed to stdout on failure,
#                           mimicking real gh which prints the error body
#                           even with --jq)
#   rules-<branch>.out     (stdout for ruleset endpoint)
#   rules-<branch>.rc      (exit code, default 0)
#   rules-<branch>.err     (stderr text, default empty)
_build_fake_gh() {
  local _dir="$1" _bin="$2"
  mkdir -p "$_bin"
  cat > "$_bin/gh" <<FAKEGH
#!/bin/sh
set -e
# Refuse non-GET methods
for _a in "\$@"; do
  case "\$_a" in
    POST|PUT|DELETE|PATCH) echo "FAIL: non-GET method: \$_a" >&2; exit 99 ;;
  esac
done
case "\$*" in
  *--method*)
    for _a in "\$@"; do
      case "\$_a" in
        POST|PUT|DELETE|PATCH) echo "FAIL: non-GET method: \$_a" >&2; exit 99 ;;
      esac
    done ;;
esac
# Route by endpoint
_ep=""
for _a in "\$@"; do
  case "\$_a" in repos/*) _ep="\$_a"; break ;; esac
done
_branch=""
case "\$_ep" in
  */branches/*/protection/required_status_checks)
    _branch="\$(printf '%s' "\$_ep" | sed 's|.*/branches/\(.*\)/protection/.*|\1|')"
    _rc_file="$_dir/classic-\${_branch}.rc"
    _out_file="$_dir/classic-\${_branch}.out"
    _err_file="$_dir/classic-\${_branch}.err"
    _body_file="$_dir/classic-\${_branch}.body"
    if [ -f "\$_rc_file" ]; then
      _rc="\$(cat "\$_rc_file")"
      [ -f "\$_body_file" ] && cat "\$_body_file"
      [ -f "\$_err_file" ] && cat "\$_err_file" >&2
      exit "\$_rc"
    fi
    [ -f "\$_err_file" ] && cat "\$_err_file" >&2
    [ -f "\$_out_file" ] && cat "\$_out_file"
    exit 0 ;;
  */rules/branches/*)
    _branch="\$(printf '%s' "\$_ep" | sed 's|.*/rules/branches/||')"
    _rc_file="$_dir/rules-\${_branch}.rc"
    _out_file="$_dir/rules-\${_branch}.out"
    _err_file="$_dir/rules-\${_branch}.err"
    if [ -f "\$_rc_file" ]; then
      _rc="\$(cat "\$_rc_file")"
      [ -f "\$_err_file" ] && cat "\$_err_file" >&2
      exit "\$_rc"
    fi
    [ -f "\$_err_file" ] && cat "\$_err_file" >&2
    [ -f "\$_out_file" ] && cat "\$_out_file"
    exit 0 ;;
  *) echo "unexpected: \$*" >&2; exit 1 ;;
esac
FAKEGH
  chmod +x "$_bin/gh"
}

# _plant_legacy_config BODY -- write config at the legacy config/ path.
_plant_legacy_config() {
  mkdir -p "$SCRATCH_ROOT/config"
  printf '%s\n' "$1" > "$SCRATCH_ROOT/config/project-config.yaml"
}

# _full_config EXTRA_YAML -- emit a project-config with all required fields
# so that the positional `resolve-config.sh project_config_path` succeeds.
_full_config() {
  local _plugin_root
  _plugin_root="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  cat <<EOF
project_name: test-project
date: "2026-01-01"
framework_version: "1.0.0"
installed_path: "$_plugin_root"
project_path: "$SCRATCH_ROOT"
project_root: "$SCRATCH_ROOT"
$1
EOF
}

# _plant_full_config EXTRA_YAML -- plant a full config at .gaia/config/.
_plant_full_config() {
  _plant_config "$(_full_config "$1")"
}

# _plant_full_legacy_config EXTRA_YAML -- plant at legacy config/ path.
_plant_full_legacy_config() {
  _plant_legacy_config "$(_full_config "$1")"
}

# _run_gh_block GH_DATA GH_BIN -- extract and run the SKILL.md gh block
# with the given fake gh, returning the run result via bats `run`.
_run_gh_block() {
  local _gh_data="$1" _gh_bin="$2"
  local _block
  _block="$(_extract_gh_block)"
  [ -n "$_block" ]

  local _script="$TEST_TMP/gh-block.sh"
  printf '#!/bin/bash\nset -euo pipefail\n%s\n' "$_block" > "$_script"
  chmod +x "$_script"

  run env \
    CLAUDE_PLUGIN_ROOT="$BATS_TEST_DIRNAME/.." \
    PROJECT_ROOT="$SCRATCH_ROOT" \
    PROJECT_PATH="$SCRATCH_REPO" \
    GAIA_PROJECT_ROOT="$SCRATCH_ROOT" \
    PATH="$_gh_bin:$PATH" \
    bash "$_script" 2>&1
}

@test "skill-md gh block: marker exists and block is extractable" {
  [ -f "$SKILL_MD" ]
  local _block
  _block="$(_extract_gh_block)"
  [ -n "$_block" ]
}

@test "skill-md gh block: both reads fine produces known blocking" {
  _plant_full_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf 'lint\nbuild\n' > "$_gh_data/classic-staging.out"
  printf 'test\n' > "$_gh_data/rules-staging.out"

  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_ls"
  grep -qF 'staging' <<< "$_ls"
}

@test "skill-md gh block: classic 404 plus empty rules gives none" {
  _plant_full_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf '1\n' > "$_gh_data/classic-staging.rc"
  printf '{"message":"Branch not protected","documentation_url":"https://docs.github.com","status":"404"}\n' > "$_gh_data/classic-staging.body"
  printf 'gh: Branch not protected (HTTP 404)\n' > "$_gh_data/classic-staging.err"
  : > "$_gh_data/rules-staging.out"

  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  [ "$_ls" = "non-blocking" ]
  if grep -q '"message"' "$(_art)"; then return 1; fi
}

@test "skill-md gh block: classic 404 plus rules with names gives known" {
  _plant_full_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf '1\n' > "$_gh_data/classic-staging.rc"
  printf '{"message":"Branch not protected","documentation_url":"https://docs.github.com","status":"404"}\n' > "$_gh_data/classic-staging.body"
  printf 'gh: Branch not protected (HTTP 404)\n' > "$_gh_data/classic-staging.err"
  printf 'lint\n' > "$_gh_data/rules-staging.out"

  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'blocking' <<< "$_ls"
  if grep -q '"message"' "$(_art)"; then return 1; fi
}

@test "skill-md gh block: classic 403 gives unknown (legacy config path)" {
  _plant_full_legacy_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf '1\n' > "$_gh_data/classic-staging.rc"
  printf '{"message":"Must have admin access","status":"403"}\n' > "$_gh_data/classic-staging.body"
  printf 'gh: Must have admin access (HTTP 403)\n' > "$_gh_data/classic-staging.err"
  printf 'lint\n' > "$_gh_data/rules-staging.out"

  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'unknown' <<< "$_ls"
}

@test "skill-md gh block: rules read fails gives unknown" {
  _plant_full_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf 'lint\n' > "$_gh_data/classic-staging.out"
  printf '1\n' > "$_gh_data/rules-staging.rc"

  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'unknown' <<< "$_ls"
}

@test "skill-md gh block: gh notice on stderr never becomes a check name" {
  _plant_full_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf 'lint\n' > "$_gh_data/classic-staging.out"
  printf 'gh: this is a notice\n' > "$_gh_data/classic-staging.err"
  printf 'build\n' > "$_gh_data/rules-staging.out"

  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  if grep -qF '| this is a notice |' "$(_art)"; then return 1; fi
  if grep -qF '| gh: this is a notice |' "$(_art)"; then return 1; fi
}

# --- stdin branch order --------------------------------------------------

@test "stdin: branch order matches first appearance not alphabetical" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  # staging appears first, main second
  run bash -c "printf 'staging\tlint\nmain\tbuild\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Header must list staging before main
  local _line
  _line="$(grep 'Required checks' "$(_art)")"
  local _stg_pos _main_pos
  _stg_pos="$(printf '%s' "$_line" | awk '{print index($0, "staging")}')"
  _main_pos="$(printf '%s' "$_line" | awk '{print index($0, "main")}')"
  [ "$_stg_pos" -gt 0 ]
  [ "$_main_pos" -gt 0 ]
  [ "$_stg_pos" -lt "$_main_pos" ]

  # Status cell for lint: "blocking (staging)" must appear before any main ref
  local _lint_status
  _lint_status="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'staging' <<< "$_lint_status"
}

@test "skill-md gh block: fake gh fails on non-GET method" {
  local _gh_data="$TEST_TMP/gh-data"
  local _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"

  run "$_gh_bin/gh" api repos/x/y/z --method POST 2>&1
  [ "$status" -eq 99 ]
  grep -qF 'non-GET' <<< "$output"
}

# --- How to invoke block test ------------------------------------------------

# _extract_invoke_block -- extract the first fenced bash block after
# "### How to invoke" from SKILL.md.
_extract_invoke_block() {
  awk '
  /^### How to invoke/ { in_section = 1; next }
  in_section && /^```bash/ { in_block = 1; next }
  in_block && /^```/ { exit }
  in_block { print }
  ' "$SKILL_MD"
}

@test "skill-md invoke block: config at .gaia/config with promotion chain" {
  _plant_full_config "$(cat <<'YAMLEOF'
stacks:
  - name: app
    language: python
    paths: ["src/**"]
  - name: web
    language: node
    paths: ["web/**"]
ci_cd:
  promotion_chain:
    - id: staging
      branch: staging
    - id: production
      branch: main
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"

  local _block
  _block="$(_extract_invoke_block)"
  [ -n "$_block" ]

  local _script="$TEST_TMP/invoke-block.sh"
  printf '#!/bin/bash\nset -euo pipefail\n%s\n' "$_block" > "$_script"
  chmod +x "$_script"

  run env \
    CLAUDE_PLUGIN_ROOT="$BATS_TEST_DIRNAME/.." \
    PROJECT_ROOT="$SCRATCH_ROOT" \
    PROJECT_PATH="$SCRATCH_REPO" \
    bash "$_script" 2>&1
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Promotion chain from config appears in the document.
  grep -qF 'staging' "$(_art)"
  grep -qF 'main' "$(_art)"
  grep -q 'Promotion chain' "$(_art)"
}

# --- Plural word matching in stage kind table --------------------------------

@test "docs-only: stage kind matches plural form (bats-tests)" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "plural.yml" "$(cat <<'YAMLEOF'
name: plural-test
on:
  pull_request:
    branches: [staging]
jobs:
  bats-tests:
    name: bats-tests
    runs-on: ubuntu-latest
    steps:
      - run: echo test
  semgrep-rule-test:
    name: semgrep-rule-test
    runs-on: ubuntu-latest
    steps:
      - run: echo test
  coverage-report:
    name: coverage-report
    runs-on: ubuntu-latest
    steps:
      - run: echo cov
YAMLEOF
)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/plural.yml" \
     "$SCRATCH_ROOT/.github/workflows/plural.yml"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # "test" row must include both bats-tests (plural) and semgrep-rule-test (singular)
  local _test_row
  _test_row="$(awk -F'|' '{ gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); if ($2 == "test") print }' "$(_art)")"
  grep -qF 'bats-tests' <<< "$_test_row"
  grep -qF 'semgrep-rule-test' <<< "$_test_row"
  # "coverage" must NOT match "coverage-report" via plural (coverage != coverages)
  # but should match by whole word ("coverage" in "coverage-report").
  # "runner" and "latest" must not match anything.
  if grep -qF 'runner' <<< "$_test_row"; then return 1; fi
}

# --- stdin empty-name and double-stdin edge cases ----------------------------

@test "stdin: branch with only an empty-name line appears as unknown" {
  _plant_config "$(_multi_stack_config)"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows"
  cp "$SCRATCH_REPO/.github/workflows/ci.yml" \
     "$SCRATCH_ROOT/.github/workflows/ci.yml"

  run bash -c "printf 'staging\tlint\nmain\t\n' \
    | '$GENERATOR' --docs-only \
        --required-checks-stdin \
        --project-root '$SCRATCH_ROOT' 2>&1"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Header must list both branches.
  local _hdr
  _hdr="$(grep 'Required checks' "$(_art)")"
  grep -qF 'staging' <<< "$_hdr"
  grep -qF 'main' <<< "$_hdr"
  grep -q 'main (unknown)' <<< "$_hdr"
  # staging before main (input order).
  local _sp _mp
  _sp="$(printf '%s' "$_hdr" | awk '{print index($0, "staging")}')"
  _mp="$(printf '%s' "$_hdr" | awk '{print index($0, "main")}')"
  [ "$_sp" -lt "$_mp" ]
  # lint cell: blocking on staging, unknown on main.
  local _ls
  _ls="$(_row_field "$(_art)" "lint" 4)"
  grep -qF 'staging' <<< "$_ls"
  grep -qF 'unknown' <<< "$_ls"
}

@test "docs-only: two =- sources refuses (stdin read once)" {
  local _empty_root="$TEST_TMP/double-stdin"
  mkdir -p "$_empty_root"

  run bash -c "printf 'lint\n' \
    | '$GENERATOR' --docs-only \
        --required-checks 'a=-' --required-checks 'b=-' \
        --project-root '$_empty_root' 2>&1"
  [ "$status" -eq 2 ]
  grep -qF 'stdin' <<< "$output"
  # Nothing created.
  local _count
  _count="$(find "$_empty_root" -mindepth 1 2>/dev/null | wc -l | tr -d ' ')"
  [ "$_count" -eq 0 ]
}
