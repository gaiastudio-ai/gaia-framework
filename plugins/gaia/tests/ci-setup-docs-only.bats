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

# _cell FILE JOB_ID FIELD_INDEX [LINE] -- a cell of the LINE-th (default first)
# job row with this Job ID.  Unlike _row_field_by_jobid it allows an escaped
# pipe in a cell.  Compare the result with =: a search for "blocking" also
# finds "non-blocking".
_cell() {
  sed 's/\\|/<pipe>/g' "$1" | awk -F '|' -v id="$2" -v i="$3" -v want="${4:-1}" '
  {
    cell = $3
    gsub(/^[[:space:]]+|[[:space:]]+$/, "", cell)
    if (NF == 7 && cell == id && ++n == want) {
      # No exit here: sed would get a broken pipe on a long document.
      f = $i
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", f)
      print f
    }
  }
  '
}

# _expect JOB_ID STATUS [LINE] -- the job row has exactly this status.
_expect() {
  local _got
  _got="$(_cell "$(_art)" "$1" 4 "${3:-1}")"
  [ "$_got" = "$2" ] || {
    printf 'job %s row %s: expected "%s", got "%s"\n' "$1" "${3:-1}" "$2" "$_got" >&2
    return 1
  }
}

# _unmatched FILE -- the section that lists required checks without a job.
_unmatched() {
  awk '/^### Required checks with no matching job/ { on = 1; next }
       /^## / { on = 0 }
       on' "$1"
}

# _document NAME... -- write the document for the workflows in SCRATCH_REPO
# with these required checks on main.
_document() {
  printf '%s\n' "$@" > "$TEST_TMP/required-main.txt"
  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "main=$TEST_TMP/required-main.txt"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
  [ -f "$(_art)" ]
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
  # Never look for a project above the scratch folder.
  export GAIA_NO_PROJECT_WALKUP=1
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

@test "docs-only: dynamic matrix with literal text, a fitting name is unknown" {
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
  _expect run-tests "unknown (staging, could be: run-tests (core))"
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
  _expect run-tests "unknown"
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
  printf 'called-job / inner-gate\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # Inner check names are unknown.
  [ "$(_cell "$(_art)" called-job 2)" = "called-job (inner names unknown)" ]
  # The required name with the calling job as prefix is attributed to this job.
  _expect called-job "unknown (staging, could be: called-job / inner-gate)"
  if grep -qF '| no matching job |' "$(_art)"; then return 1; fi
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

  # The other name cannot be read, so its status is not known.
  _expect all-checks "unknown"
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
  printf 'actual-job-name / inner-check\nmy-caller-workflow / other\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  _expect actual-job-name "unknown (staging, could be: actual-job-name / inner-check)"
  local _list
  _list="$(_unmatched "$(_art)")"
  grep -qF '| my-caller-workflow / other | staging | unknown' <<< "$_list"
  grep -q '| actual-job-name / inner-check | staging | unknown' <<< "$_list"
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
  _expect build "unknown (staging, could be: build-staging)"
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
  [ "$_all_status" = "unknown" ]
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
  printf 'lint\r\nbuild\r\nother\r\n' > "$TEST_TMP/required-staging.txt"

  run _run_gen --docs-only \
    --project-root "$SCRATCH_ROOT" \
    --required-checks "staging=$TEST_TMP/required-staging.txt"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  _expect lint "blocking (staging)"
  _expect build "blocking (staging)"
  # The name is written without the carriage return.
  grep -qF '| other | staging | no matching job |' "$(_art)"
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
  _expect verify "blocking (staging)"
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
  # a-1-b-2-c fits (all parts in order). a-1-c does not (missing -b- middle).
  _expect ab "unknown (staging, could be: a-1-b-2-c)"
  local _list
  _list="$(_unmatched "$(_art)")"
  grep -q 'a-1-b-2-c | staging | unknown' <<< "$_list"
  # a-1-c does not fit, but the names of the job are not known.
  grep -qF 'a-1-c | staging | unknown' <<< "$_list"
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
    --required-checks "staging=$TEST_TMP/req.txt" \
    --required-checks "main=unknown"
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  _expect lint "blocking (staging), unknown (main)"
  _expect build "non-blocking (staging), unknown (main)"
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
  # Must NOT crash. The check name should include the reason.
  grep -q 'obj-job.*check names not certain from the file' "$(_art)"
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
  _line="$(grep '^Required checks supplied' "$(_art)")"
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
  _expect lint "blocking (staging)"
  _expect build "non-blocking"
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
  _line="$(grep '^Required checks supplied' "$(_art)")"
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
  # Neither the project configuration nor a workflow file may change.
  { _snap "$SCRATCH_REPO/.github"; _snap "$SCRATCH_ROOT/.gaia/config"; } > "$TEST_TMP/before"
  grep -qF 'project-config.yaml' "$TEST_TMP/before"

  run env \
    CLAUDE_PLUGIN_ROOT="$BATS_TEST_DIRNAME/.." \
    PROJECT_ROOT="$SCRATCH_ROOT" \
    PROJECT_PATH="$SCRATCH_REPO" \
    bash "$_script" 2>&1
  [ "$status" -eq 0 ]

  [ -f "$(_art)" ]
  # The chain can only come from the configuration.
  grep -qxF '| staging | staging |' "$(_art)"
  grep -qxF '| production | main |' "$(_art)"
  { _snap "$SCRATCH_REPO/.github"; _snap "$SCRATCH_ROOT/.gaia/config"; } | diff "$TEST_TMP/before" -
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

# ===========================================================================
# A required check is never called non-blocking by guess
# ===========================================================================

@test "names: matrix values keep the order written in the workflow" {
  _plant_workflow "order.yml" "$(cat <<'YAMLEOF'
name: order
on: [pull_request]
jobs:
  build:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        python-version: ["3.12", "3.13"]
        os: [windows-latest]
        arch: [x64]
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'build (3.12, windows-latest, x64)'
  [ "$(_cell "$(_art)" build 2 1)" = "build (3.12, windows-latest, x64)" ]
  _expect build "blocking (main)" 1
  [ "$(_cell "$(_art)" build 2 2)" = "build (3.13, windows-latest, x64)" ]
  _expect build "non-blocking" 2
  if grep -qF '| no matching job |' "$(_art)"; then return 1; fi
}

@test "names: matrix job that calls a reusable workflow" {
  _plant_workflow "mcall.yml" "$(cat <<'YAMLEOF'
name: mcall
on: [pull_request]
jobs:
  mcall:
    strategy:
      matrix:
        lang: [go, rust]
    uses: octo/shared/.github/workflows/r.yml@v1
YAMLEOF
)"
  _document 'mcall (go) / unit'
  [ "$(_cell "$(_art)" mcall 2 1)" = "mcall (go) (inner names unknown)" ]
  _expect mcall "unknown (main, could be: mcall (go) / unit)" 1
  [ "$(_cell "$(_art)" mcall 2 2)" = "mcall (rust) (inner names unknown)" ]
  _expect mcall "unknown" 2
  if grep -qF '| no matching job |' "$(_art)"; then return 1; fi
}

@test "names: reusable job with a matrix that is only known in the run" {
  _plant_workflow "mcall.yml" "$(cat <<'YAMLEOF'
name: mcall
on: [pull_request]
jobs:
  one:
    strategy: {matrix: "${{ fromJSON(needs.plan.outputs.m) }}"}
    uses: octo/shared/.github/workflows/r.yml@v1
  two:
    strategy: {matrix: "${{ fromJSON(needs.plan.outputs.m) }}"}
    uses: octo/shared/.github/workflows/r.yml@v1
YAMLEOF
)"
  _document 'one (go) / unit'
  _expect one "unknown (main, could be: one (go) / unit)"
  # No required check fits job two, but its names are not known.
  _expect two "unknown"
}

@test "names: reusable job with a matrix expression in its name" {
  _plant_workflow "xcall.yml" "$(cat <<'YAMLEOF'
name: xcall
on: [pull_request]
jobs:
  xcall:
    name: X ${{ matrix.lang }}
    strategy:
      matrix:
        lang: [go, rust]
    uses: octo/shared/.github/workflows/r.yml@v1
YAMLEOF
)"
  _document 'X go / unit'
  [ "$(_cell "$(_art)" xcall 2 1)" = "X go (inner names unknown)" ]
  _expect xcall "unknown (main, could be: X go / unit)" 1
  _expect xcall "unknown" 2
  if grep -qF '| no matching job |' "$(_art)"; then return 1; fi
}

@test "names: reusable job with an unresolved expression in its name" {
  _plant_workflow "ycall.yml" "$(cat <<'YAMLEOF'
name: ycall
on: [pull_request]
jobs:
  hit:
    name: Y ${{ github.event_name }}
    uses: octo/shared/.github/workflows/r.yml@v1
  miss:
    name: Z ${{ github.event_name }}
    uses: octo/shared/.github/workflows/r.yml@v1
  pure:
    name: ${{ github.event_name }}
    uses: octo/shared/.github/workflows/r.yml@v1
YAMLEOF
)"
  _document 'Y push / unit'
  _expect hit "unknown (main, could be: Y push / unit)"
  _expect miss "unknown"
  _expect pure "unknown"
}

@test "names: matrix expression with a fallback" {
  _plant_workflow "fb.yml" "$(cat <<'YAMLEOF'
name: fb
on: [pull_request]
jobs:
  hit:
    name: fb ${{ matrix.z || 'none' }}
    runs-on: ubuntu-latest
    strategy: {matrix: {z: [q]}}
    steps: [{run: "true"}]
  miss:
    name: other ${{ matrix.z || 'none' }}
    runs-on: ubuntu-latest
    strategy: {matrix: {z: [q]}}
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'fb q'
  _expect hit "unknown (main, could be: fb q)"
  _expect miss "unknown"
  if grep -qF '| no matching job |' "$(_art)"; then return 1; fi
}

@test "names: an unresolved name without a match is unknown per branch" {
  _plant_workflow "tpl.yml" "$(cat <<'YAMLEOF'
name: tpl
on: [pull_request]
jobs:
  plain:
    name: ref ${{ github.ref_name }}
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
  mixed:
    name: mix ${{ matrix.a }} ${{ github.ref_name }}
    runs-on: ubuntu-latest
    strategy: {matrix: {a: [1]}}
    steps: [{run: "true"}]
YAMLEOF
)"
  printf 'lint\n' > "$TEST_TMP/req.txt"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "main=$TEST_TMP/req.txt" --required-checks "dev=none"
  [ "$status" -eq 0 ]
  # No check at all is required on dev, so that part is certain.
  _expect plain "non-blocking (dev), unknown (main)"
  _expect mixed "non-blocking (dev), unknown (main)"
}

@test "names: expressions side by side and with braces inside" {
  _plant_workflow "expr.yml" "$(cat <<'YAMLEOF'
name: expr
on: [pull_request]
jobs:
  side:
    name: side ${{ github.a }}${{ github.b }} end
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
  braces:
    name: v${{ format('{0}-{1}', github.a, '}}') }}
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'side 12 end' 'v1-2'
  _expect side "unknown (main, could be: side 12 end)"
  _expect braces "unknown (main, could be: v1-2)"
}

@test "names: an expression that comes out empty" {
  _plant_workflow "empty.yml" "$(cat <<'YAMLEOF'
name: empty
on: [pull_request]
jobs:
  win:
    name: Windows ${{ fromJSON(matrix.ft) && '(free-threading)' || '' }}
    strategy:
      matrix:
        ft: [false, true]
    uses: octo/shared/.github/workflows/r.yml@v1
  mid:
    name: unit ${{ inputs.a }} tests${{ inputs.b }}
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'Windows / Build and test (x64)' 'Windows (free-threading) / Build' 'unit tests' 'Windowsill'
  _expect win "unknown (main, could be: Windows / Build and test (x64), and 1 more)" 1
  _expect mid "unknown (main, could be: unit tests)"
  local _list
  _list="$(_unmatched "$(_art)")"
  [ "$(grep -c '| main | unknown' <<< "$_list")" -eq 4 ]
  # It does not fit, so no row names it.
  if grep -qF 'could be: Windowsill' "$(_art)"; then return 1; fi
}

@test "names: letters outside ASCII and pattern characters are plain text" {
  _plant_workflow "chars.yml" "$(cat <<'YAMLEOF'
name: chars
on: [pull_request]
jobs:
  emoji:
    name: "🐍 Prüfung ${{ github.a }} on ${{ github.b }} ok"
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
  signs:
    name: "c++ [a.b] (x|y) ^$ ${{ github.a }}?"
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
YAMLEOF
)"
  _document '🐍 Prüfung aéé on b ok' 'c++ [a.b] (x|y) ^$ 1?' 'c++ [aXb] (x|y) ^$ 1?'
  _expect emoji "unknown (main, could be: 🐍 Prüfung aéé on b ok)"
  _expect signs "unknown (main, could be: c++ [a.b] (x<pipe>y) ^\$ 1?)"
  grep -qF 'c++ [aXb]' <<< "$(_unmatched "$(_art)")"
}

@test "names: other spaces than in the workflow are unknown" {
  _plant_workflow "space.yml" "$(cat <<'YAMLEOF'
name: space
on: [pull_request]
jobs:
  one:
    name: "my  job "
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
  two:
    name: "grid "
    runs-on: ubuntu-latest
    strategy: {matrix: {v: [1]}}
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'my job' 'grid (1)'
  _expect one "unknown (main, could be: my job)"
  _expect two "unknown (main, could be: grid (1))"
  if grep -qF '| no matching job |' "$(_art)"; then return 1; fi
}

@test "names: numbers in a matrix are written as GitHub shows them" {
  _plant_workflow "num.yml" "$(cat <<'YAMLEOF'
name: num
on: [pull_request]
jobs:
  num:
    runs-on: ubuntu-latest
    strategy: {matrix: {v: [3.10, 1.0, "3.10", true]}}
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'num (3.1)' 'num (1)' 'num (true)'
  _expect num "blocking (main)" 1
  _expect num "blocking (main)" 2
  _expect num "non-blocking" 3
  _expect num "blocking (main)" 4
  [ "$(_cell "$(_art)" num 2 3)" = "num (3.10)" ]
}

@test "names: matrix forms that cannot be expanded" {
  _plant_workflow "forms.yml" "$(cat <<'YAMLEOF'
name: forms
on: [pull_request]
jobs:
  only-include:
    runs-on: ubuntu-latest
    strategy: {matrix: {include: [{os: linux}, {os: mac}]}}
    steps: [{run: "true"}]
  empty-value:
    runs-on: ubuntu-latest
    strategy: {matrix: {os: [""]}}
    steps: [{run: "true"}]
  no-list:
    runs-on: ubuntu-latest
    strategy: {matrix: {os: []}}
    steps: [{run: "true"}]
  text:
    runs-on: ubuntu-latest
    strategy: "${{ fromJSON(needs.plan.outputs.s) }}"
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'only-include (mac)' 'empty-value' 'text (1)'
  _expect only-include "non-blocking" 1
  _expect only-include "blocking (main)" 2
  # GitHub leaves an empty value out.
  _expect empty-value "blocking (main)"
  _expect no-list "unknown"
  _expect text "unknown (main, could be: text (1))"
  # A row exists for each of them.
  [ -n "$(_cell "$(_art)" no-list 2)" ]
  grep -q 'text (1).*unknown' <<< "$(_unmatched "$(_art)")"
}

@test "names: a long matrix name that GitHub may shorten is unknown" {
  local _long
  _long="$(printf '%0120d' 0 | tr 0 a)"
  _plant_workflow "long.yml" "$(cat <<YAMLEOF
name: long
on: [pull_request]
jobs:
  long:
    runs-on: ubuntu-latest
    strategy: {matrix: {v: [$_long]}}
    steps: [{run: "true"}]
YAMLEOF
)"
  _document "long ($(printf '%s' "$_long" | cut -c1-91)..."
  _expect long "unknown (main, could be: long ($(printf '%s' "$_long" | cut -c1-91)...)"
  _document "long ($_long)"
  _expect long "unknown (main, could be: long ($_long))"
  _document "lint"
  _expect long "unknown"
}

@test "names: a long name of a matrix known only in the run is unknown" {
  _plant_workflow "long2.yml" "$(cat <<'YAMLEOF'
name: long2
on: [pull_request]
jobs:
  long2:
    runs-on: ubuntu-latest
    strategy: {matrix: "${{ fromJSON(needs.plan.outputs.m) }}"}
    steps: [{run: "true"}]
YAMLEOF
)"
  _document "long2 ($(printf '%090d' 0)..."
  _expect long2 "unknown (main, could be: long2 ($(printf '%090d' 0)...)"
  # It fits no job, but the names of the job are not known.
  _document "$(printf '%097d' 0)..."
  grep -q '0\.\.\. | main | unknown (a job' <<< "$(_unmatched "$(_art)")"
}

@test "called workflow: its jobs report under the calling job" {
  _plant_workflow "caller.yml" "$(cat <<'YAMLEOF'
name: caller
on: [pull_request]
jobs:
  plain:
    uses: ./.github/workflows/inner.yml
  grid:
    strategy: {matrix: {lang: [go]}}
    uses: ./.github/workflows/inner.yml
  second:
    uses: ./.github/workflows/other.yml
YAMLEOF
)"
  _plant_workflow "inner.yml" "$(cat <<'YAMLEOF'
name: inner
on: {workflow_call: {}}
jobs:
  unit: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
  docs: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
  tpl: {name: "t ${{ inputs.x }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _plant_workflow "other.yml" "$(cat <<'YAMLEOF'
name: other
on: workflow_call
jobs:
  unit: {name: docs, runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _document 'plain / unit' 'grid (go) / docs' 'unit'
  _expect plain "blocking (main)"
  _expect grid "blocking (main)"
  _expect second "non-blocking"
  [ "$(_cell "$(_art)" unit 2 1)" = "unit (reported under the calling job)" ]
  _expect unit "blocking (main)" 1
  _expect docs "blocking (main)"
  _expect tpl "unknown"
  # other.yml has a job with the same name, but it reports as "second / docs".
  _expect unit "non-blocking" 2
  # The names of job tpl are not known, so nothing is certain about the rest.
  grep -qF '| unit | main | unknown' <<< "$(_unmatched "$(_art)")"
  grep -v 'tpl:' "$SCRATCH_REPO/.github/workflows/inner.yml" > "$TEST_TMP/inner.yml"
  mv "$TEST_TMP/inner.yml" "$SCRATCH_REPO/.github/workflows/inner.yml"
  _document 'unit'
  # No job reports the bare name.
  grep -qF '| unit | main | no matching job |' <<< "$(_unmatched "$(_art)")"
}

@test "called workflow: through a second workflow, and with its own trigger" {
  _plant_workflow "top.yml" "$(cat <<'YAMLEOF'
name: top
on: [pull_request]
jobs:
  a: {uses: ./.github/workflows/mid.yml}
YAMLEOF
)"
  _plant_workflow "mid.yml" "$(cat <<'YAMLEOF'
name: mid
on: [workflow_call]
jobs:
  b: {uses: ./.github/workflows/leaf.yml}
YAMLEOF
)"
  _plant_workflow "leaf.yml" "$(cat <<'YAMLEOF'
name: leaf
on: {workflow_call: null, push: null}
jobs:
  c: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
  d: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _document 'a / b / c' 'd'
  _expect a "blocking (main)"
  _expect b "blocking (main)"
  _expect c "blocking (main)"
  _expect d "blocking (main)"
}

@test "called workflow: without a caller in this repository" {
  _plant_workflow "shared.yml" "$(cat <<'YAMLEOF'
name: shared
on: [workflow_call]
jobs:
  unit: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
  docs: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _plant_workflow "ext.yml" "$(cat <<'YAMLEOF'
name: ext
on: [pull_request]
jobs:
  far: {uses: octo/this/.github/workflows/shared.yml@main}
YAMLEOF
)"
  _document 'far / unit'
  _expect far "unknown (main, could be: far / unit)"
  _expect unit "unknown (main, could be: far / unit)"
  _expect docs "unknown"
}

@test "names: a skipped matrix job may report its name without values" {
  _plant_workflow "skip2.yml" "$(cat <<'YAMLEOF'
name: skip2
on: [pull_request]
jobs:
  grid:
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    strategy: {matrix: {v: [1]}}
    steps: [{run: "true"}]
YAMLEOF
)"
  _document 'grid'
  _expect grid "unknown (main, could be: grid)"
  # Also when another job has exactly that name.
  _plant_workflow "same.yml" "$(printf 'name: same\non: push\njobs:\n  other: {name: grid, runs-on: x, steps: []}\n')"
  _document 'grid'
  _expect grid "unknown (main, could be: grid)"
  _expect other "blocking (main)"
  rm -f "$SCRATCH_REPO/.github/workflows/same.yml"
  _document 'grid'
  grep -q '| grid | main | unknown' <<< "$(_unmatched "$(_art)")"
}

@test "names: a skipped reusable job may report its own name" {
  _plant_workflow "skip.yml" "$(cat <<'YAMLEOF'
name: skip
on: [pull_request]
jobs:
  gate: {uses: octo/shared/.github/workflows/r.yml@v1}
YAMLEOF
)"
  _document 'gate'
  _expect gate "unknown (main, could be: gate)"
  grep -q '| gate | main | unknown' <<< "$(_unmatched "$(_art)")"
  # Also when another name fits the job.
  _document 'gate' 'gate / unit'
  _expect gate "unknown (main, could be: gate, and 1 more)"
  grep -q '| gate | main | unknown' <<< "$(_unmatched "$(_art)")"
}

@test "blocking: a caller needs a real inner name, a removed job is not one" {
  _plant_workflow "top.yml" "$(cat <<'YAMLEOF'
name: top
on: [pull_request]
jobs:
  call: {uses: ./.github/workflows/inner.yml}
  grid:
    strategy: {matrix: {lang: [go, rust]}}
    uses: ./.github/workflows/inner.yml
YAMLEOF
)"
  _plant_workflow "inner.yml" "$(cat <<'YAMLEOF'
name: inner
on: workflow_call
jobs:
  unit: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  local _list
  _document 'call / removed-job'
  _expect call "non-blocking"
  _expect unit "non-blocking"
  grep -qF '| call / removed-job | main | no matching job |' <<< "$(_unmatched "$(_art)")"
  # The names are known, so the row says where they come from.
  [ "$(_cell "$(_art)" call 2)" = "call (reports the jobs of ./.github/workflows/inner.yml)" ]
  # A real name next to an outdated one, and one combination of a matrix.
  _document 'call / unit' 'call / removed-job' 'grid (rust) / unit'
  _expect call "blocking (main)"
  _expect grid "non-blocking" 1
  _expect grid "blocking (main)" 2
  _expect unit "blocking (main)"
  _list="$(_unmatched "$(_art)")"
  [ "$(grep -c '| main |' <<< "$_list")" -eq 1 ]
  grep -qF '| call / removed-job | main | no matching job |' <<< "$_list"
}

@test "blocking: a caller whose inner names are only partly known" {
  _plant_workflow "top.yml" "$(cat <<'YAMLEOF'
name: top
on: [pull_request]
jobs:
  call: {uses: ./.github/workflows/inner.yml}
  gone: {uses: ./.github/workflows/missing.yml}
  plain: {uses: ./.github/workflows/not-called.yml}
  dash: {name: "${{ github.a }}", uses: ./.github/workflows/inner.yml}
YAMLEOF
)"
  _plant_workflow "inner.yml" "$(cat <<'YAMLEOF'
name: inner
on: workflow_call
jobs:
  tpl: {name: "deploy ${{ inputs.env }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
  dyn:
    strategy: {matrix: "${{ fromJSON(inputs.m) }}"}
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
YAMLEOF
)"
  _plant_workflow "not-called.yml" "$(cat <<'YAMLEOF'
name: not-called
on: push
jobs:
  p: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _document 'call / deploy prod' 'call / removed' 'gone / x' 'plain / y'
  _expect call "unknown (main, could be: call / deploy prod)"
  _expect gone "unknown (main, could be: gone / x)"
  _expect plain "unknown (main, could be: plain / y)"
  [ "$(_cell "$(_art)" gone 2)" = "gone (inner names unknown)" ]
  _expect dash "unknown (main, could be: call / deploy prod)"
  _document 'call / dyn (1)'
  _expect call "unknown (main, could be: call / dyn (1))"
  _expect dyn "unknown (main, could be: call / dyn (1))"
  # Not all names are known, so nothing is certain.
  _document 'lint'
  _expect call "unknown"
  _expect gone "unknown"
}

@test "blocking: a caller through a second workflow uses the names of the last one" {
  _plant_workflow "top.yml" "$(printf 'on: push\njobs:\n  a: {uses: ./.github/workflows/mid.yml}\n')"
  _plant_workflow "mid.yml" "$(printf 'on: workflow_call\njobs:\n  b: {uses: ./.github/workflows/leaf.yml}\n')"
  _plant_workflow "leaf.yml" "$(printf 'on: workflow_call\njobs:\n  c: {runs-on: x, steps: []}\n')"
  _document 'a / b / old' 'a / c'
  _expect a "non-blocking"
  _expect b "non-blocking"
  _expect c "non-blocking"
  [ "$(grep -c 'no matching job |' <<< "$(_unmatched "$(_art)")")" -eq 2 ]
  # The old name of a caller: every caller is known, so this is certain.
  _document 'renamed / b / c'
  _expect c "non-blocking"
  grep -qF '| renamed / b / c | main | no matching job |' <<< "$(_unmatched "$(_art)")"
  # A skipped second caller reports only its own name.
  _document 'a / b'
  _expect a "unknown (main, could be: a / b)"
  _expect b "unknown (main, could be: a / b)"
}

@test "blocking: a workflow that calls itself still gives a document" {
  _plant_workflow "loop.yml" "$(printf 'on: [push, workflow_call]\njobs:\n  l: {uses: ./.github/workflows/loop.yml}\n  e: {runs-on: x, steps: []}\n')"
  # Far more calls in a row than the names are followed.
  local _deep
  _deep="$(printf 'l / %.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16)e"
  _document 'l / e' "$_deep"
  _expect l "blocking (main)"
  grep -qF "| $_deep | main | unknown" <<< "$(_unmatched "$(_art)")"
}

@test "blocking: a caller whose inner name has an expression and is shortened" {
  _plant_workflow "top.yml" "$(printf 'on: push\njobs:\n  call: {uses: ./.github/workflows/inner.yml}\n')"
  _plant_workflow "inner.yml" "$(cat <<'YAMLEOF'
on: workflow_call
jobs:
  tpl:
    name: "run ${{ matrix.a || 'none' }} with a tail"
    strategy: {matrix: {a: [1]}}
    runs-on: ubuntu-latest
    steps: [{run: "true"}]
YAMLEOF
)"
  local _short
  _short="call / run $(printf '%093d' 0)..."
  _document "$_short"
  _expect call "unknown"
  _expect tpl "unknown"
  grep -qF "| $_short | main | unknown (a job" <<< "$(_unmatched "$(_art)")"
  _document 'call / walk 1...'
  _expect call "unknown"
}

@test "blocking: a caller whose own long name is shortened" {
  local _long _short
  _long="$(printf '%0120d' 0)"
  _short="call ($(printf '%s' "$_long" | cut -c1-91)... / unit"
  _plant_workflow "top.yml" "$(cat <<YAMLEOF
on: push
jobs:
  call:
    strategy: {matrix: {v: ["$_long"]}}
    uses: ./.github/workflows/inner.yml
YAMLEOF
)"
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n  docs: {runs-on: x, steps: []}\n')"
  _document "$_short"
  _expect call "unknown (main, could be: $_short)"
  _expect unit "unknown (main, could be: $_short)"
  grep -qF "| $_short | main | unknown (a job" <<< "$(_unmatched "$(_art)")"
  _expect docs "unknown"
  _document "call ($_long) / unit"
  _expect call "unknown (main, could be: call ($_long) / unit)"
  _expect unit "unknown (main, could be: call ($_long) / unit)"
}

@test "blocking: an unrelated check that fits a pattern is unknown" {
  _plant_workflow "tpl.yml" "$(cat <<'YAMLEOF'
name: tpl
on: [pull_request]
jobs:
  tpl: {name: "deploy ${{ inputs.env }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
  one: {name: "a-${{ inputs.x }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
  two: {name: "a-b-${{ inputs.y }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  printf 'deploy docs\na-b-1\n' > "$TEST_TMP/req.txt"
  printf 'deploy docs\ndeploy x\ndeploy y\n' > "$TEST_TMP/rel.txt"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "main=$TEST_TMP/req.txt" --required-checks "rel=$TEST_TMP/rel.txt" \
    --required-checks "dev=unknown" --required-checks "free=none"
  [ "$status" -eq 0 ]
  _expect tpl "non-blocking (free), unknown (dev), unknown (main, could be: deploy docs), unknown (rel, could be: deploy docs, and 2 more)"
  _expect one "non-blocking (free), unknown (dev), unknown (main, could be: a-b-1), unknown (rel)"
  _expect two "non-blocking (free), unknown (dev), unknown (main, could be: a-b-1), unknown (rel)"
  # The list agrees with the rows.
  grep -q '| deploy docs | main | unknown' <<< "$(_unmatched "$(_art)")"
  if grep -qF 'no matching job |' <<< "$(_unmatched "$(_art)")"; then return 1; fi
}

@test "blocking: a check that another job reports is not named as a candidate" {
  _plant_workflow "two.yml" "$(cat <<'YAMLEOF'
name: two
on: [pull_request]
jobs:
  core: {name: run core, runs-on: ubuntu-latest, steps: [{run: "true"}]}
  tpl: {name: "run ${{ inputs.x }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
  sign: {name: "🐍", runs-on: ubuntu-latest, steps: [{run: "true"}]}
  sign-call: {name: "🎉", uses: octo/shared/.github/workflows/r.yml@v1}
YAMLEOF
)"
  _document 'run core' '🐍' '🎉 / x'
  _expect core "blocking (main)"
  _expect tpl "unknown"
  # A name without letters is still a name.
  _expect sign "blocking (main)"
  _expect sign-call "unknown (main, could be: 🎉 / x)"
}

@test "no matching job: says unknown when a job or file could not be read" {
  _plant_workflow "pure.yml" "$(cat <<'YAMLEOF'
name: pure
on: [pull_request]
jobs:
  p: {name: "${{ github.a }}", runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _document 'lint'
  grep -q '| lint | main | unknown' <<< "$(_unmatched "$(_art)")"
  rm -f "$SCRATCH_REPO/.github/workflows/pure.yml"
  _plant_workflow "bad.yml" "jobs: [unclosed"
  _document 'lint'
  grep -q '| lint | main | unknown' <<< "$(_unmatched "$(_art)")"
}

@test "secrets: braces in an expression, computed names and unreadable files" {
  _plant_workflow "sec.yml" "$(cat <<'YAMLEOF'
name: sec
on: [pull_request]
jobs:
  s:
    runs-on: ubuntu-latest
    steps: [{run: "echo ${{ format('{0}', secrets.IN_BRACES) }}"}]
YAMLEOF
)"
  _plant_workflow "computed.yml" "$(cat <<'YAMLEOF'
name: computed
on: [pull_request]
jobs:
  s:
    runs-on: ubuntu-latest
    steps: [{run: "echo ${{ secrets[matrix.name] }}"}]
YAMLEOF
)"
  _plant_workflow "words.yml" "$(cat <<'YAMLEOF'
name: words
on: [pull_request]
jobs:
  s:
    if: contains(github.ref, 'secrets') && needs.a.outputs.secrets
    runs-on: ubuntu-latest
    steps: [{run: "echo ${{ secrets['QUOTED'] }}"}]
YAMLEOF
)"
  _plant_workflow "bad.yml" "jobs: [unclosed"
  _document 'lint'
  grep -qF '| IN_BRACES | .github/workflows/sec.yml |' "$(_art)"
  grep -qF '| QUOTED | .github/workflows/words.yml |' "$(_art)"
  grep -qF '| (unknown) | .github/workflows/computed.yml (computed name) |' "$(_art)"
  grep -qF '| (unknown) | .github/workflows/bad.yml (file could not be read) |' "$(_art)"
  if grep -q '(unknown).*\(sec\|words\)\.yml' "$(_art)"; then return 1; fi
}

@test "docs-only: plain-text branches and a jobs list do not stop the run" {
  _plant_workflow "text.yml" "$(cat <<'YAMLEOF'
name: text
on: {push: {branches: main, tags: v1}}
jobs:
  lint: {runs-on: ubuntu-latest, steps: [{run: "true"}]}
YAMLEOF
)"
  _plant_workflow "list.yml" "$(printf 'name: list\non: push\njobs: [a]\n')"
  _document 'lint'
  # The tag v1 can be on the last commit of the pull request.
  _expect lint "unknown (main, could be: lint, depends on the trigger)"
  grep -qF 'push [main] tags: v1' "$(_art)"
  grep -qF 'unknown (not a workflow)' "$(_art)"
}

# ===========================================================================
# Firm answers only when every name a job can report is known
# ===========================================================================

# _reason JOB_ID TEXT [LINE] -- the Check Name cell gives this reason.
_reason() {
  local _got
  _got="$(_cell "$(_art)" "$1" 2 "${3:-1}")"
  case "$_got" in *"$2"*) return 0 ;; esac
  printf 'job %s: no "%s" in "%s"\n' "$1" "$2" "$_got" >&2
  return 1
}

# _listed NAME TEXT -- the list of required checks without a job has this row.
_listed() {
  grep -qF "| $1 | main | $2" <<< "$(_unmatched "$(_art)")"
}

@test "certain: an empty matrix value in a job that calls a workflow" {
  _plant_workflow "top.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  image:
    strategy: {matrix: {variant: ['', '-alpine', null]}}
    uses: ./.github/workflows/build.yml
  two:
    strategy: {matrix: {variant: [''], os: [l]}}
    uses: ./.github/workflows/build.yml
YAMLEOF
)"
  _plant_workflow "build.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n  docs: {runs-on: x, steps: []}\n')"
  _document 'image / unit'
  _expect image "blocking (main)" 1
  _expect image "non-blocking" 2
  _expect image "blocking (main)" 3
  _expect two "non-blocking"
  _expect unit "blocking (main)"
  _expect docs "non-blocking"
  [ -z "$(_unmatched "$(_art)")" ]
  _document 'image (-alpine) / docs' 'two (l) / unit' 'image () / unit' 'two / unit'
  _expect image "non-blocking" 1
  _expect image "blocking (main)" 2
  _expect two "blocking (main)"
  _expect unit "blocking (main)"
  _expect docs "blocking (main)"
  _listed 'image () / unit' 'no matching job'
  _listed 'two / unit' 'no matching job'
}

@test "certain: a matrix known only in the run may leave the values out" {
  _plant_workflow "top.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  image:
    strategy: {matrix: "${{ fromJSON(inputs.m) }}"}
    uses: ./.github/workflows/build.yml
  far:
    strategy: {matrix: {v: ['']}}
    uses: octo/shared/.github/workflows/r.yml@v1
YAMLEOF
)"
  _plant_workflow "build.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  _document 'image / unit' 'far / job'
  _expect image "unknown (main, could be: image / unit)"
  _expect far "unknown (main, could be: far / job)"
  _reason far "(inner names unknown)"
  _listed 'image / unit' 'unknown'
  _listed 'far / job' 'unknown'
  _expect unit "unknown (main, could be: image / unit)"
}

@test "certain: one job with uncertain names makes the whole list unknown" {
  _plant_workflow "a.yml" "$(printf 'on: push\njobs:\n  sure: {runs-on: x, steps: []}\n')"
  _document 'gone' 'sure'
  _listed 'gone' 'no matching job'
  _expect sure "blocking (main)"
  _plant_workflow "b.yml" "$(printf 'on: push\njobs:\n  open: {name: "x ${{ github.a }}", runs-on: x, steps: []}\n')"
  _document 'gone' 'sure'
  _listed 'gone' 'unknown (a job whose check name is not certain may report it)'
  _expect open "unknown"
  _reason open "(check names unknown until run)"
  _document 'gone'
  _expect sure "non-blocking"
}

@test "certain: matrix include and exclude with fixed values" {
  _plant_workflow "inc.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  only:
    runs-on: "${{ matrix.os }}"
    strategy: {matrix: {include: [{os: linux, v: 1}, {os: mac, v: ''}]}}
    steps: []
  both:
    runs-on: x
    strategy:
      matrix:
        os: [linux, mac]
        v: [1, 2]
        exclude: [{os: MAC, v: 2}]
        include: [{os: linux, extra: seen}, {os: win, note: n}, {v: 3, os: linux}]
    steps: []
YAMLEOF
)"
  _document 'only (linux, 1)' 'only (mac)' 'both (linux, 1)' 'both (win, n)' 'both (3, linux)' 'both (mac, 2)' 'both (linux, 1, seen)' 'only (mac, )'
  _expect only "blocking (main)" 1
  _expect only "blocking (main)" 2
  [ "$(_cell "$(_art)" only 5 2)" = "mac" ]
  _expect both "blocking (main)" 1
  _expect both "non-blocking" 2
  _expect both "non-blocking" 3
  _expect both "blocking (main)" 4
  _expect both "blocking (main)" 5
  [ -z "$(_cell "$(_art)" both 2 6)" ]
  _listed 'both (mac, 2)' 'no matching job'
  _listed 'both (linux, 1, seen)' 'no matching job'
  _listed 'only (mac, )' 'no matching job'
}

@test "certain: matrix forms without a proven name are unknown with a reason" {
  _plant_workflow "odd.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  under: {strategy: {matrix: {v: [1_000]}}, runs-on: x, steps: []}
  expo: {strategy: {matrix: {v: [1e3]}}, runs-on: x, steps: []}
  object: {strategy: {matrix: {v: [{a: 1}]}}, runs-on: x, steps: []}
  mixed: {strategy: {matrix: {v: [1], include: [{v: "1"}]}}, runs-on: x, steps: []}
  foreign: {strategy: {matrix: {v: [1, 2], exclude: [{v: 1, w: 1}]}}, runs-on: x, steps: []}
  twice: {strategy: {matrix: {v: [1], V: [2]}}, runs-on: x, steps: []}
  value: {strategy: {matrix: {v: ["${{ github.a }}"]}}, runs-on: x, steps: []}
  number: {name: 3.10, runs-on: x, steps: []}
  text: later
YAMLEOF
)"
  _document 'lint'
  local _j
  for _j in under expo object mixed foreign twice number text; do
    _expect "$_j" "unknown"
    _reason "$_j" "(check names not certain from the file)"
  done
  _expect value "unknown"
  _reason value "(check names unknown until run)"
  _listed lint "unknown"
}

@test "certain: names with matrix values, an unset key and brackets" {
  _plant_workflow "key.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  key: {name: "k-${{ matrix['v'] }}${{ matrix.unset }}", strategy: {matrix: {v: [a, b]}}, runs-on: x, steps: []}
  tail: {name: "t ${{ matrix.unset }}", strategy: {matrix: {v: [a]}}, runs-on: x, steps: []}
YAMLEOF
)"
  _document 'k-a' 't'
  _expect key "blocking (main)" 1
  _expect key "non-blocking" 2
  # GitHub's treatment of the space left at the end is not proven for a job.
  _expect tail "unknown (main, could be: t)"
  _listed t "unknown"
}

@test "certain: a skipped matrix job may report the text of its name" {
  _plant_workflow "raw.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  raw: {name: "R (${{ matrix.v }})", strategy: {matrix: {v: [a]}}, runs-on: x, steps: []}
YAMLEOF
)"
  _document 'R (${{ matrix.v }})'
  _expect raw 'unknown (main, could be: R (${{ matrix.v }}))'
  _listed 'R (${{ matrix.v }})' "unknown"
  _document 'R (b)'
  _expect raw "non-blocking"
  _listed 'R (b)' "no matching job"
}

@test "certain: a name that differs only in case or spaces is unknown" {
  _plant_workflow "case.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  build: {name: "Build  All", runs-on: x, steps: []}
YAMLEOF
)"
  _document 'Build  All'
  _expect build "blocking (main)"
  _document 'build all'
  _expect build "unknown (main, could be: build all)"
  _listed 'build all' "unknown"
}

@test "certain: names with slashes are not split" {
  _plant_workflow "top.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  a: {name: "call / unit", runs-on: x, steps: []}
  call: {uses: ./.github/workflows/inner.yml}
YAMLEOF
)"
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n  s: {name: "x / y", runs-on: x, steps: []}\n')"
  _document 'call / unit' 'call / x'
  # Two jobs report the same name; both are blocking.
  _expect a "blocking (main)"
  _expect unit "blocking (main)"
  _expect call "blocking (main)"
  _expect s "non-blocking"
  _listed 'call / x' "no matching job"
  _document 'call / x / y'
  _expect s "blocking (main)"
  _expect a "non-blocking"
}

@test "certain: each part of a name is shortened alone" {
  local _p _c
  _p="$(printf '%060d' 0 | tr 0 p)"
  _c="$(printf '%060d' 0 | tr 0 c)"
  _plant_workflow "top.yml" "$(printf 'on: push\njobs:\n  call: {name: %s, uses: ./.github/workflows/inner.yml}\n' "$_c")"
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  p: {name: %s, runs-on: x, steps: []}\n' "$_p")"
  _document "$_c / $_p"
  _expect call "blocking (main)"
  _expect p "blocking (main)"
  # One part above 100 characters.
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  p: {name: %s, runs-on: x, steps: []}\n' "$_p$_p")"
  _document 'lint'
  _expect p "unknown"
  _reason p "(long name, GitHub may shorten it)"
  _expect call "unknown"
}

@test "certain: a called workflow with an unknown caller is unknown" {
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  # Without any caller it reports nothing.
  _document 'call / unit'
  _expect unit "non-blocking"
  _listed 'call / unit' "no matching job"
  # A call in another form than ./ may lead here.
  _plant_workflow "top.yml" "$(printf 'on: push\njobs:\n  far: {uses: $/.github/workflows/inner.yml}\n')"
  _document 'lint'
  _expect far "unknown"
  _expect unit "unknown"
  _reason unit "(another caller is possible)"
  _plant_workflow "top.yml" "$(printf 'on: push\njobs:\n  dyn: {name: "${{ github.a }}", uses: ./.github/workflows/inner.yml}\n')"
  _document 'lint'
  _expect unit "unknown"
  _reason unit "(calling job: check names unknown until run)"
}

@test "certain: a file with several documents is not read as one" {
  _plant_workflow "two.yml" "$(printf 'on: push\njobs:\n  c: {runs-on: x, steps: []}\n---\non: push\njobs:\n  d: {runs-on: x, steps: []}\n')"
  _document 'c'
  grep -qF 'unknown (parse error)' "$(_art)"
  _listed c "unknown"
}

@test "certain: a call that leads to an unreadable workflow gives the reason" {
  _plant_workflow "top.yml" "$(printf 'on: push\njobs:\n  a: {uses: ./.github/workflows/mid.yml}\n')"
  _plant_workflow "mid.yml" "$(cat <<'YAMLEOF'
on: workflow_call
jobs:
  far: {uses: octo/shared/.github/workflows/r.yml@v1}
  own: {runs-on: x, steps: []}
YAMLEOF
)"
  _document 'a / own'
  _expect a "blocking (main)"
  _document 'lint'
  _expect a "unknown"
  _reason a "(inner names unknown)"
  _listed lint "unknown"
  # Nobody calls it now, so it reports nothing: no reason is needed.
  rm -f "$SCRATCH_REPO/.github/workflows/top.yml"
  _plant_workflow "mid.yml" "$(printf 'on: workflow_call\njobs:\n  own: {name: "${{ inputs.x }}", runs-on: x, steps: []}\n')"
  _document 'lint'
  _expect own "non-blocking"
  [ "$(_cell "$(_art)" own 2)" = '${{ inputs.x }} (reported under the calling job)' ]
  _listed lint "no matching job"
}

@test "certain: more calls in a row than are followed are unknown" {
  local _i
  _plant_workflow "w0.yml" "$(printf 'on: push\njobs:\n  j0: {uses: ./.github/workflows/w1.yml}\n')"
  for _i in 1 2 3 4 5 6; do
    _plant_workflow "w$_i.yml" "$(printf 'on: workflow_call\njobs:\n  j%s: {uses: ./.github/workflows/w%s.yml}\n' "$_i" "$((_i + 1))")"
  done
  _plant_workflow "w7.yml" "$(printf 'on: workflow_call\njobs:\n  leaf: {runs-on: x, steps: []}\n')"
  _document 'lint'
  _expect j0 "unknown"
  _reason j0 "(inner names unknown)"
  _expect leaf "unknown"
  _reason leaf "(another caller is possible)"
  _listed lint "unknown"
}

@test "certain: a matrix above GitHub's limit is not written out" {
  local _v
  _v="$(awk 'BEGIN { for (i = 1; i <= 257; i++) printf "%sv%d", (i > 1 ? ", " : ""), i }')"
  _plant_workflow "big.yml" "$(printf 'on: push\njobs:\n  big: {strategy: {matrix: {v: [%s]}}, runs-on: x, steps: []}\n' "$_v")"
  _document 'lint'
  _expect big "unknown"
  [ -z "$(_cell "$(_art)" big 2 2)" ]
}

@test "certain: a name that is too slow to compare still gives a document" {
  _plant_workflow "slow.yml" "$(cat <<'YAMLEOF'
on: push
jobs:
  slow: {name: "${{ inputs.a }}-${{ inputs.b }}-${{ inputs.c }}-${{ inputs.d }}-${{ inputs.e }}-${{ inputs.f }}-end", runs-on: x, steps: []}
YAMLEOF
)"
  local _n
  _n="$(awk 'BEGIN { for (i = 0; i < 50; i++) printf "a-" }')"
  _document "${_n}1" "${_n}2"
  _expect slow "unknown"
  _listed "${_n}1" "unknown"
}

# ===========================================================================
# Blocking only when the workflow can run for a pull request to that branch
# ===========================================================================

# _triggers -- read "<status on main>~<value of on>" lines from stdin.  Each
# becomes one workflow whose only job is named "test", the check required on
# main.  Reports every line with another status.
_triggers() {
  local _want _on _i=0 _got _bad=0
  rm -rf "$SCRATCH_REPO/.github/workflows"
  : > "$TEST_TMP/triggers.txt"
  while IFS='~' read -r _want _on; do
    [ -n "$_want" ] || continue
    _i=$((_i + 1))
    printf '%s~%s~%s\n' "$_i" "$_want" "$_on" >> "$TEST_TMP/triggers.txt"
    _plant_workflow "w$_i.yml" "$(printf 'on: %s\njobs:\n  j%s: {name: test, runs-on: x, steps: []}\n' "$_on" "$_i")"
  done
  _document 'test' || return 1
  while IFS='~' read -r _i _want _on; do
    _got="$(_cell "$(_art)" "j$_i" 4)"
    case "$_want" in
      blocking) _want="blocking (main)" ;;
      unknown) _want="unknown (main, could be: test, depends on the trigger)" ;;
    esac
    if [ "$_got" != "$_want" ]; then
      printf 'on: %s\n  expected "%s", got "%s"\n' "$_on" "$_want" "$_got" >&2
      _bad=1
    fi
  done < "$TEST_TMP/triggers.txt"
  [ -s "$TEST_TMP/triggers.txt" ] && [ "$_bad" -eq 0 ]
}

@test "trigger: only the job that runs for a pull request is blocking" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  pr: {name: test, runs-on: x, steps: []}\n')"
  _plant_workflow "nightly.yml" "$(printf 'on: {schedule: [{cron: "0 0 * * *"}]}\njobs:\n  night: {name: test, runs-on: x, steps: []}\n')"
  _plant_workflow "manual.yml" "$(printf 'on: workflow_dispatch\njobs:\n  hand: {name: test, runs-on: x, steps: []}\n')"
  _document 'test'
  _expect pr "blocking (main)"
  _expect night "non-blocking"
  _expect hand "non-blocking"
  [ -z "$(_unmatched "$(_art)")" ]
}

@test "trigger: one workflow for each branch and one for tags" {
  _plant_workflow "a.yml" "$(printf 'on: {pull_request: {branches: [staging]}}\njobs:\n  stag: {name: test, runs-on: x, steps: []}\n')"
  _plant_workflow "b.yml" "$(printf 'on: {pull_request: {branches: [main]}}\njobs:\n  prod: {name: test, runs-on: x, steps: []}\n')"
  _plant_workflow "c.yml" "$(printf 'on: {push: {tags: ["v*"]}}\njobs:\n  rel: {name: test, runs-on: x, steps: []}\n')"
  printf 'test\n' > "$TEST_TMP/req.txt"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt" --required-checks "main=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]
  _expect stag "blocking (staging), non-blocking (main)"
  _expect prod "non-blocking (staging), blocking (main)"
  _expect rel "unknown (main, could be: test, depends on the trigger), unknown (staging, could be: test, depends on the trigger)"
  [ -z "$(_unmatched "$(_art)")" ]
}

@test "trigger: events that run for a pull request, and events that do not" {
  _triggers <<'EOF'
blocking~pull_request
blocking~pull_request_target
blocking~pull_request_review
blocking~[push, pull_request]
blocking~{pull_request: null, schedule: [{cron: "0 0 * * *"}]}
blocking~{pull_request: {types: [labeled]}}
non-blocking~{pull_request: {types: [closed]}}
non-blocking~{pull_request: {types: closed}}
non-blocking~[schedule, workflow_dispatch]
non-blocking~{release: {types: [published]}}
non-blocking~{workflow_run: {workflows: [ci], types: [completed]}}
non-blocking~[issue_comment, issues, repository_dispatch]
unknown~deployment
unknown~deployment_status
unknown~an_event_of_tomorrow
unknown~{pull_request: {types: [tomorrow]}}
unknown~{pull_request: {types: []}}
unknown~{pull_request: {branch: [main]}}
unknown~{pull_request: [main]}
unknown~{pull_request_review: {branches: [main]}}
EOF
}

@test "trigger: branch filters of a pull request" {
  _triggers <<'EOF'
blocking~{pull_request: {branches: [main]}}
blocking~{pull_request: {branches: main}}
blocking~{pull_request: {branches: ["*"]}}
blocking~{pull_request: {branches: ["**"]}}
blocking~{pull_request: {branches: ["ma*"]}}
blocking~{pull_request: {branches: ["rel-[0-9]+", main]}}
blocking~{pull_request: {branches: ["!main", main]}}
blocking~{pull_request: {branches-ignore: [staging, "rel/**"]}}
blocking~{pull_request_target: {branches: [main]}}
non-blocking~{pull_request: {branches: [staging]}}
non-blocking~{pull_request: {branches: [Main]}}
non-blocking~{pull_request: {branches: ["rel/**", "main/*", "mai", "mainx"]}}
non-blocking~{pull_request: {branches: ["rel-[0-9]+"]}}
non-blocking~{pull_request: {branches: ["**", "!main"]}}
non-blocking~{pull_request: {branches: ["*/*"]}}
non-blocking~{pull_request: {branches-ignore: ["ma**"]}}
non-blocking~{pull_request_target: {branches: [staging]}}
blocking~{pull_request: {branches: ["mai[a-n]"]}}
blocking~{pull_request: {branches: ["mainx?"]}}
blocking~{pull_request: {branches: ["ma[ij]+n+"]}}
blocking~{pull_request: {branches-ignore: ["[0-9]+.[0-9]+"]}}
blocking~{pull_request: {branches: [main, "**/main"]}}
non-blocking~{pull_request: {branches: ["mai[a-m]"]}}
non-blocking~{pull_request: {branches: ["mainx+"]}}
non-blocking~{pull_request: {branches: ["ma.n", "mai", "ain"]}}
non-blocking~{pull_request: {branches: ["**", "!mai[n]"]}}
non-blocking~{pull_request: {branches-ignore: ["mai[n]"]}}
non-blocking~{pull_request: {branches: ["x**/main", "mix?**/main"]}}
unknown~{pull_request: {branches: ["**/main"]}}
unknown~{pull_request: {branches: ["mx?**/ain"]}}
unknown~{pull_request: {branches: ["mai[n"]}}
unknown~{pull_request: {branches: ["mai[z-a]"]}}
unknown~{pull_request: {branches: ["**", "!**/main"]}}
unknown~{pull_request: {branches-ignore: ["**/main"]}}
unknown~{pull_request: {branches-ignore: ["!main"]}}
unknown~{pull_request: {branches-ignore: ["!staging", main]}}
unknown~{pull_request: {branches: ["!staging"]}}
unknown~{pull_request: {branches: []}}
unknown~{pull_request: {branches: null}}
unknown~{pull_request: {branches: [1.0]}}
unknown~{pull_request: {branches: [main], branches-ignore: [staging]}}
EOF
}

@test "trigger: a branch name with a slash" {
  _plant_workflow "a.yml" "$(printf 'on: {pull_request: {branches: ["*"]}}\njobs:\n  one: {name: test, runs-on: x, steps: []}\n')"
  _plant_workflow "b.yml" "$(printf 'on: {pull_request: {branches: ["rel/*"]}}\njobs:\n  two: {name: test, runs-on: x, steps: []}\n')"
  _plant_workflow "c.yml" "$(printf 'on: {pull_request: {branches: ["rel.1"]}}\njobs:\n  dot: {name: test, runs-on: x, steps: []}\n')"
  printf 'test\n' > "$TEST_TMP/req.txt"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "rel/1=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]
  _expect one "non-blocking"
  _expect two "blocking (rel/1)"
  _expect dot "non-blocking"
}

@test "trigger: a push counts when it runs for the branch of the pull request" {
  _triggers <<'EOF'
blocking~push
blocking~{push: null}
blocking~{push: {branches: ["**"]}}
blocking~{push: {branches: ["**", "!main", "!bot/**"], tags: ["!**"]}}
blocking~{push: {branches-ignore: [main, "bot/**"]}}
non-blocking~{push: {branches: [main]}}
unknown~{push: {tags: ["v*"]}}
unknown~{push: {tags-ignore: ["v*"]}}
unknown~{push: {tags: ["v*"], paths: ["src/**"]}}
unknown~{push: {branches: [main], tags: ["v*"]}}
unknown~{push: {branches: [main], tags-ignore: ["v*"]}}
unknown~{push: {branches: [staging]}}
unknown~{push: {branches: [main, "feature/**"]}}
unknown~{push: {branches: ["*"]}}
unknown~{push: {branches: ["**", "!**/x"]}}
unknown~{push: {branches: ["!main"]}}
unknown~{push: {branches: []}}
unknown~{push: {branches-ignore: ["*"]}}
unknown~{push: {branches: ["**"], branches-ignore: [main]}}
unknown~{push: {types: [opened]}}
blocking~{push: {branches: [main]}, pull_request: {branches: [main]}}
unknown~{push: {branches: [staging]}, pull_request: {branches: [staging]}}
EOF
}

@test "trigger: a path filter does not change the answer" {
  # A required check of a workflow left out by its path filter stays pending,
  # so the pull request waits for it all the same.
  _triggers <<'EOF'
blocking~{pull_request: {paths: ["src/**"]}}
blocking~{pull_request: {paths-ignore: ["docs/**"]}}
blocking~{pull_request: {branches: [main], paths: ["src/**", "!src/x/**"]}}
blocking~{push: {paths: ["src/**"]}}
non-blocking~{pull_request: {branches: [staging], paths: ["src/**"]}}
non-blocking~{push: {branches: [main], paths: ["src/**"]}}
EOF
}

@test "trigger: no form of a path filter changes the answer" {
  local _p _k
  # Every sign of the pattern grammar, alone and next to others, and forms that
  # GitHub may refuse: the check does not report then, and the merge waits too.
  for _p in '["**"]' '["**/*"]' '["*"]' '["**.md"]' '["**/*.md"]' '["**/README.md"]' '["*.md"]' \
    '["docs/**"]' '["docs/**", "**/README.md"]' '["**/docs/**"]' '["src/?.c"]' '["a+/b"]' '["v[0-9]/**"]' \
    '["[ab]**"]' '["!src/**"]' '["**", "!src/**"]' '["src/**", "!**.md"]' '["a\\*b"]' '"**.md"' '[]' '[1]' 'null'; do
    for _k in paths paths-ignore; do
      printf 'blocking~{pull_request: {%s: %s}}\n' "$_k" "$_p"
      printf 'blocking~{push: {%s: %s}}\n' "$_k" "$_p"
      printf 'non-blocking~{pull_request: {branches: [staging], %s: %s}}\n' "$_k" "$_p"
      printf 'non-blocking~{push: {branches: [main], %s: %s}}\n' "$_k" "$_p"
      printf 'unknown~{pull_request: {branches: ["**/x", "m**/"], %s: %s}}\n' "$_k" "$_p"
    done
  done > "$TEST_TMP/filters"
  printf 'blocking~{pull_request: {paths: ["src/**"], paths-ignore: ["**.md"]}}\n' >> "$TEST_TMP/filters"
  _triggers < "$TEST_TMP/filters"
}

@test "trigger: a merge queue alone is unknown, next to a pull request it changes nothing" {
  _triggers <<'EOF'
unknown~merge_group
unknown~{merge_group: {types: [checks_requested]}}
unknown~{merge_group: null, pull_request: {branches: [staging]}}
blocking~{merge_group: null, pull_request: {branches: [main]}}
blocking~[merge_group, pull_request]
EOF
}

@test "trigger: a required name that no pull request run reports is listed" {
  _plant_workflow "nightly.yml" "$(printf 'on: {schedule: [{cron: "0 0 * * *"}]}\njobs:\n  test: {runs-on: x, steps: []}\n  odd: {name: "${{ github.a }}", runs-on: x, steps: []}\n')"
  _document 'test' 'other'
  _expect test "non-blocking"
  # Its name is not certain, but it never reports to a pull request.
  _expect odd "non-blocking"
  _listed test "no matching job for a pull request (only in a workflow that does not run for one)"
  _listed other "no matching job |"
  _plant_workflow "queue.yml" "$(printf 'on: merge_group\njobs:\n  queue: {name: test, runs-on: x, steps: []}\n')"
  _document 'test'
  _listed test "unknown"
}

@test "trigger: a required name is listed for the branch that misses it" {
  _plant_workflow "a.yml" "$(printf 'on: {pull_request: {branches: [staging]}}\njobs:\n  test: {runs-on: x, steps: []}\n')"
  printf 'test\n' > "$TEST_TMP/req.txt"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt" --required-checks "main=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]
  _listed test "no matching job for a pull request"
  if _unmatched "$(_art)" | grep -qF '| staging |'; then return 1; fi
  # A name that may fit is uncertain only for the branch the job runs for.
  _plant_workflow "a.yml" "$(printf 'on: {pull_request: {branches: [staging]}}\njobs:\n  test: {name: Test, runs-on: x, steps: []}\n')"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "staging=$TEST_TMP/req.txt" --required-checks "main=$TEST_TMP/req.txt"
  [ "$status" -eq 0 ]
  _listed test "no matching job |"
  grep -qF '| test | staging | unknown' <<< "$(_unmatched "$(_art)")"
}

@test "trigger: a called workflow runs when its caller runs" {
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  _plant_workflow "top.yml" "$(printf 'on: {schedule: [{cron: "0 0 * * *"}]}\njobs:\n  call: {uses: ./.github/workflows/inner.yml}\n')"
  _document 'call / unit'
  _expect call "non-blocking"
  _expect unit "non-blocking"
  _listed 'call / unit' "no matching job for a pull request"
  # Through a second workflow, the first one in the row decides.
  _plant_workflow "mid.yml" "$(printf 'on: workflow_call\njobs:\n  call: {uses: ./.github/workflows/inner.yml}\n')"
  _plant_workflow "pr.yml" "$(printf 'on: pull_request\njobs:\n  far: {uses: ./.github/workflows/mid.yml}\n')"
  _document 'far / call / unit'
  _expect far "blocking (main)"
  _expect unit "blocking (main)"
  _plant_workflow "pr.yml" "$(printf 'on: {pull_request: {branches: [staging]}}\njobs:\n  far: {uses: ./.github/workflows/mid.yml}\n')"
  _document 'far / call / unit'
  _expect far "non-blocking"
  _expect unit "non-blocking"
}

@test "trigger: a called workflow with its own trigger" {
  _plant_workflow "inner.yml" "$(printf 'on: {workflow_call: null, schedule: [{cron: "0 0 * * *"}]}\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  _plant_workflow "top.yml" "$(printf 'on: pull_request\njobs:\n  call: {uses: ./.github/workflows/inner.yml}\n')"
  _document 'unit'
  _expect unit "non-blocking"
  _document 'call / unit'
  _expect unit "blocking (main)"
}

# --- Required workflows and checks of other apps ------------------------------

# _document_with ARGS... -- write the document with these arguments.
_document_with() {
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" "$@"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
}

@test "required workflow: named in the document, never none required" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {runs-on: x, steps: []}\n')"
  _document_with --required-checks main=none \
    --required-workflow "main=.github/workflows/scan.yml@42" --required-workflow "main=.github/workflows/b.yml"
  if grep -qF 'none required' "$(_art)"; then return 1; fi
  grep -qF 'main (no required checks, 2 required workflows)' "$(_art)"
  grep -qF '| .github/workflows/scan.yml (repository 42) | main |' "$(_art)"
  grep -qF '| .github/workflows/b.yml | main |' "$(_art)"
  _expect test "non-blocking"
}

@test "required workflow: a file with the same path here is unknown" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {runs-on: x, steps: []}\n  call: {uses: ./.github/workflows/inner.yml}\n')"
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  _plant_workflow "docs.yml" "$(printf 'on: pull_request\njobs:\n  docs: {runs-on: x, steps: []}\n')"
  printf 'docs\n' > "$TEST_TMP/req.txt"
  _document_with --required-checks "main=$TEST_TMP/req.txt" --required-workflow "main=.github/workflows/ci.yml@1"
  _expect docs "blocking (main)"
  _expect test "unknown (main, a rule requires a workflow with this path)"
  _expect call "unknown (main, a rule requires a workflow with this path)"
  _expect unit "unknown (main, a rule requires a workflow with this path)"
  grep -qF 'main (1 required check, 1 required workflow)' "$(_art)"
  _document_with --required-checks main=none --required-workflow "main=.github/workflows/ci.yml@1"
  _expect test "unknown (main, a rule requires a workflow with this path)"
  _expect docs "non-blocking"
}

@test "required workflow: a check of a workflow here that a rule requires is unknown" {
  # A rule ignores the filters of the workflow, so it runs for main as well.
  _plant_workflow "scan.yml" "$(printf 'on: {pull_request: {branches: [staging]}}\njobs:\n  scan: {runs-on: x, steps: []}\n')"
  printf 'scan\n' > "$TEST_TMP/req.txt"
  _document_with --required-checks "main=$TEST_TMP/req.txt" --required-workflow "main=.github/workflows/scan.yml@1"
  _expect scan "unknown (main, a rule requires a workflow with this path)"
  _listed scan "unknown (a workflow that a rule requires may report it) |"
  # Without the rule the filter counts, and the answer is firm.
  _document_with --required-checks "main=$TEST_TMP/req.txt"
  _listed scan "no matching job for a pull request (only in a workflow that does not run for one) |"
}

@test "required workflow: a check of a workflow in another repository is unknown" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {runs-on: x, steps: []}\n')"
  printf 'scan\n' > "$TEST_TMP/req.txt"
  _document_with --required-checks "main=$TEST_TMP/req.txt" --required-checks "staging=$TEST_TMP/req.txt" \
    --required-workflow "main=.github/workflows/org-scan.yml@42"
  _expect test "non-blocking"
  grep -qF '| scan | main | unknown (a workflow that a rule requires may report it) |' <<< "$(_unmatched "$(_art)")"
  # The rule is only for main; staging keeps its firm answer.
  grep -qF '| scan | staging | no matching job |' <<< "$(_unmatched "$(_art)")"
}

@test "required workflow: refused without a branch and a path" {
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  local _v
  for _v in "main" "=x" "main="; do
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" --required-workflow "$_v"
    [ "$status" -eq 2 ]
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" --other-app-check "$_v"
    [ "$status" -eq 2 ]
  done
  # A branch without any answer about its checks stays unknown.
  _document_with --required-workflow "main=.github/workflows/scan.yml"
  _expect lint "unknown"
  grep -qF 'main (unknown, 1 required workflow)' "$(_art)"
}

@test "other app: a check of another app is not a workflow job" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {runs-on: x, steps: []}\n')"
  _document_with --required-checks main=none --other-app-check "main=test"
  _expect test "non-blocking"
  _listed test "reported by another app, not by a workflow job"
  grep -qF 'main (1 required check)' "$(_art)"
}

# _rule_answers CLASSIC RULES -- run the block of the skill page with a gh that
# applies the real --jq filter to these answers.  An empty CLASSIC means the
# branch is not protected.
_rule_answers() {
  _plant_full_config "$(printf 'ci_cd:\n  promotion_chain:\n    - {id: production, branch: main}\n')"
  local _dir="$TEST_TMP/answers"
  mkdir -p "$_dir"
  printf '%s' "$1" > "$_dir/classic"
  printf '%s' "$2" > "$_dir/rules"
  cat > "$_dir/gh" <<EOF
#!/bin/sh
_f="$_dir/rules"
case "\$2" in *protection*)
  _f="$_dir/classic"
  [ -s "\$_f" ] || { echo "gh: Branch not protected (HTTP 404)" >&2; exit 1; } ;;
esac
while [ \$# -gt 0 ]; do
  [ "\$1" = "--jq" ] && { jq -r "\$2" "\$_f"; exit \$?; }
  shift
done
cat "\$_f"
EOF
  chmod +x "$_dir/gh"
  _run_gh_block "$_dir" "$_dir"
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
}

@test "skill-md gh block: a rule that requires a workflow is named" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {runs-on: x, steps: []}\n')"
  _rule_answers '' '[{"type":"deletion"},{"type":"workflows","parameters":{"workflows":[{"path":".github/workflows/scan.yml","repository_id":42,"ref":"refs/heads/main"}]}}]'
  if grep -qF 'none required' "$(_art)"; then return 1; fi
  grep -qF '| .github/workflows/scan.yml (repository 42) | main |' "$(_art)"
  _expect test "non-blocking"
  _rule_answers '' '[{"type":"workflows","parameters":{"workflows":[{"path":".github/workflows/scan.yml","repository_id":42}]}},{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"test"}]}}]'
  _expect test "blocking (main)"
  grep -qF 'main (1 required check, 1 required workflow)' "$(_art)"
}

@test "skill-md gh block: the app of a required check is read" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {runs-on: x, steps: []}\n  lint: {runs-on: x, steps: []}\n')"
  _rule_answers '' '[{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"test","integration_id":99},{"context":"lint","integration_id":15368}]}}]'
  _expect test "non-blocking"
  _expect lint "blocking (main)"
  _listed test "reported by another app"
  _rule_answers '{"contexts":["test","lint"],"checks":[{"context":"test","app_id":null},{"context":"lint","app_id":99}]}' '[]'
  _expect test "blocking (main)"
  _expect lint "non-blocking"
  # Without the newer list the names count for every app.
  _rule_answers '{"contexts":["test","lint"]}' '[]'
  _expect test "blocking (main)"
  _expect lint "blocking (main)"
  _rule_answers '{"contexts":["test"],"checks":[{"context":"test","app_id":-1}]}' '[]'
  _expect test "blocking (main)"
}

# --- Rules for certain names that had no test --------------------------------

@test "certain: a caller may be in a workflow file that cannot be read" {
  _plant_workflow "inner.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  _plant_workflow "bad.yml" "jobs: [unclosed"
  _document 'call / unit'
  _expect unit "unknown (main, could be: call / unit)"
  _reason unit "(another caller is possible)"
}

@test "certain: an include entry that fits no combination puts the listed keys first" {
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {strategy: {matrix: {os: [linux], include: [{note: n, os: win}]}}, runs-on: x, steps: []}\n')"
  _document 'a (win, n)'
  _expect a "non-blocking" 1
  _expect a "blocking (main)" 2
}

@test "certain: long names, control characters and an empty matrix are unknown" {
  local _long
  _long="$(awk 'BEGIN { for (i = 0; i < 60; i++) printf "\303\274" }')"
  _plant_workflow "a.yml" "$(cat <<EOF
on: pull_request
jobs:
  long: {name: "$_long", runs-on: x, steps: []}
  tab: {name: "one\\ttwo", runs-on: x, steps: []}
  none: {strategy: {matrix: null}, runs-on: x, steps: []}
EOF
)"
  _document 'lint'
  _expect long "unknown"
  _reason long "(long name, GitHub may shorten it)"
  _expect tab "unknown"
  _expect none "unknown"
  _listed lint "unknown"
}

@test "certain: a matrix up to GitHub's limit is written out" {
  local _v
  _v="$(awk 'BEGIN { for (i = 1; i <= 256; i++) printf "%sv%d", (i > 1 ? ", " : ""), i }')"
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {strategy: {matrix: {v: [%s]}}, runs-on: x, steps: []}\n' "$_v")"
  _document 'a (v256)'
  _expect a "non-blocking" 1
  _expect a "blocking (main)" 256
}

@test "certain: two required names that differ only in case" {
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {name: Build, runs-on: x, steps: []}\n')"
  _document 'build' 'Build'
  _expect a "blocking (main)"
  _listed build "unknown"
  _document 'Build' 'build'
  _expect a "blocking (main)"
}

# ===========================================================================
# One rule for the options: --docs-only anywhere means "the document or nothing"
# ===========================================================================

# _hand_kept_project -- a project whose CI files a wrong call would overwrite.
_hand_kept_project() {
  _plant_config "$(_multi_stack_config)"
  mkdir -p "$SCRATCH_ROOT/.github/workflows" "$SCRATCH_ROOT/.gaia/ci-scripts"
  local _f
  for _f in selective-tests gaia-release gaia-pre-merge; do
    printf 'name: %s by hand\non: pull_request\njobs:\n  mine: {runs-on: x, steps: []}\n' "$_f" \
      > "$SCRATCH_ROOT/.github/workflows/$_f.yml"
  done
  printf 'by hand\n' > "$SCRATCH_ROOT/.gaia/ci-scripts/MANIFEST.sha256"
}

# _tree -- every path under the project, links and folders too, with the hash
# of every file.
_tree() {
  (cd "$SCRATCH_ROOT" && find . | LC_ALL=C sort &&
   find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort)
}

# _orders PREFIX GROUP... -- every order of the groups, one call per line.
_orders() {
  local _prefix="$1"
  shift
  [ $# -gt 0 ] || { printf '%s\n' "${_prefix#;}"; return 0; }
  local _n=$# _k=0 _head
  while [ "$_k" -lt "$_n" ]; do
    _head="$1"
    shift
    _orders "$_prefix;$_head" "$@"
    set -- "$@" "$_head"
    _k=$((_k + 1))
  done
}

# _option_table -- every order of --docs-only, --project-root, --config and one
# more option; every option that takes a value also without it and with a value
# that starts with "-".  Parts of a call are separated by ";".
_option_table() {
  local _root="--project-root;$SCRATCH_ROOT" _config _o _v _x
  _config="--config;$SCRATCH_ROOT/.gaia/config/project-config.yaml"
  _orders "" --docs-only "$_root" "$_config"
  _orders "" --docs-only --project-root "$_config"
  _orders "" --docs-only "$_root" --config
  for _x in --regenerate --required-checks-stdin --surprise; do
    _orders "" --docs-only "$_root" "$_config" "$_x"
  done
  while IFS=' ' read -r _o _v; do
    for _x in "$_o;$_v" "$_o" "$_o;-x"; do
      _orders "" --docs-only "$_root" "$_config" "$_x"
    done
  done <<EOF
--provider github-actions
--stack python
--repo-root $SCRATCH_ROOT
--required-checks main=none
--required-workflow main=scan.yml
--other-app-check main=license
--project-slice svc
EOF
}

# _wanted CALL -- what the rule says about a call, worked out without the
# script: "document" or "refused".
_wanted() {
  local _next="" _t
  local IFS=';'
  # shellcheck disable=SC2086
  set -- $1
  for _t in "$@"; do
    if [ "$_next" = value ]; then
      case "$_t" in -*) printf refused; return 0 ;; esac
      _next=""
      continue
    fi
    case "$_t" in
      --docs-only|--required-checks-stdin) : ;;
      --provider|--stack|--project-root|--config|--repo-root|--required-checks|--required-workflow|--other-app-check) _next=value ;;
      *) printf refused; return 0 ;;
    esac
  done
  if [ "$_next" = value ]; then printf refused; else printf document; fi
}

@test "options: every order, with and without values, gives the document or a refusal" {
  _hand_kept_project
  local _before _call _want _rc _calls=0 _documents=0 _bad=0
  _before="$(_tree)"
  _option_table > "$TEST_TMP/table.txt"
  while IFS= read -r _call <&3; do
    _calls=$((_calls + 1))
    _want="$(_wanted "$_call")"
    _rc=0
    (IFS=';'
     # shellcheck disable=SC2086
     set -f; exec "$GENERATOR" $_call) > "$TEST_TMP/out.txt" 2>&1 < /dev/null || _rc=$?
    if [ "$_want" = document ]; then
      _documents=$((_documents + 1))
      if [ "$_rc" -ne 0 ] || [ ! -s "$(_art)" ]; then
        printf 'no document (exit %s): %s\n' "$_rc" "$_call" >&2; _bad=$((_bad + 1))
      fi
      rm -f "$(_art)"
    elif [ "$_rc" -ne 2 ]; then
      printf 'not refused (exit %s): %s\n' "$_rc" "$_call" >&2; _bad=$((_bad + 1))
    fi
    if [ "$(_tree)" != "$_before" ]; then
      printf 'files changed: %s\n' "$_call" >&2
      return 1
    fi
  done 3< "$TEST_TMP/table.txt"
  printf '%s calls, %s documents, %s wrong\n' "$_calls" "$_documents" "$_bad"
  [ "$_calls" -eq 594 ]
  [ "$_documents" -eq 174 ]
  [ "$_bad" -eq 0 ]
}

@test "options: --project-slice without a value in front of --docs-only names the conflict" {
  _hand_kept_project
  local _before
  _before="$(_tree)"
  run _run_gen --project-root "$SCRATCH_ROOT" \
    --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml" --project-slice --docs-only
  [ "$status" -eq 2 ]
  # The message ends there; the exit code is not part of it.
  grep -q -- '--docs-only and --project-slice are mutually exclusive$' <<< "$output"
  # An option of the other mode does not hide the conflict.
  run _run_gen --project-slice svc --out x --docs-only --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 2 ]
  grep -qF -- '--docs-only and --project-slice are mutually exclusive' <<< "$output"
  [ "$(_tree)" = "$_before" ]
}

@test "options: a misspelled --docs-only never generates" {
  _hand_kept_project
  local _before _w
  _before="$(_tree)"
  for _w in --docs-only=true --docs-only-x; do
    run _run_gen --project-root "$SCRATCH_ROOT" \
      --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml" --stack "$_w"
    [ "$status" -eq 2 ]
    [ "$(_tree)" = "$_before" ]
  done
}

@test "options: an empty value is refused" {
  _hand_kept_project
  local _before _o
  _before="$(_tree)"
  for _o in --provider --stack --config --repo-root --required-checks --required-workflow; do
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT" "$_o" ""
    [ "$status" -eq 2 ]
    grep -qF -- "$_o requires a value" <<< "$output"
  done
  [ "$(_tree)" = "$_before" ]
}

@test "options: the second lock stops every generating function before its first write" {
  _hand_kept_project
  local _before _f
  _before="$(_tree)"
  # The parser is replaced by one that takes every call for a normal one.
  for _f in "" python; do
    run bash -c '
      set -- "$1" "$2" "$3"
      . "$1"
      eval "_parse_docs_only_args() { DOCS_ONLY=0; PROVIDER=github-actions; STACK=\"$3\"; PROJECT_ROOT=\"$2\"
        CONFIG=\"$2/.gaia/config/project-config.yaml\"; [ -z \"$3\" ] || CONFIG=\"\"; }"
      main --stack --docs-only' _ "$GENERATOR" "$SCRATCH_ROOT" "$_f"
    [ "$status" -eq 2 ]
    grep -qF 'nothing was generated' <<< "$output"
    [ "$(_tree)" = "$_before" ]
  done
  # Each function alone.
  for _f in _generate_selective_tests _generate_release_workflow _vendor_engine_scripts _generate_single_stack; do
    run bash -c '
      . "$1"
      _CALL_ARGS=(--provider --docs-only)
      PROVIDER=github-actions; STACK=python; PROJECT_ROOT="$2"
      "$3" "$2/.gaia/config/project-config.yaml" "$2"' _ "$GENERATOR" "$SCRATCH_ROOT" "$_f"
    [ "$status" -eq 2 ]
    grep -qF 'nothing was generated' <<< "$output"
    [ "$(_tree)" = "$_before" ]
  done
}

# ===========================================================================
# The document is the only file written, also with links and folders in the way
# ===========================================================================

@test "target: ci-setup.md as a folder or a link is refused" {
  _hand_kept_project
  local _before _kind _dir="$SCRATCH_ROOT/.gaia/artifacts/test-artifacts"
  printf 'mine\n' > "$SCRATCH_ROOT/other.md"
  for _kind in folder link-to-folder link-to-file dangling; do
    rm -rf "$_dir/ci-setup.md"
    case "$_kind" in
      folder) mkdir "$_dir/ci-setup.md" ;;
      link-to-folder) ln -s "$SCRATCH_ROOT/.github/workflows" "$_dir/ci-setup.md" ;;
      link-to-file) ln -s "$SCRATCH_ROOT/other.md" "$_dir/ci-setup.md" ;;
      dangling) ln -s "$SCRATCH_ROOT/.github/workflows/new.yml" "$_dir/ci-setup.md" ;;
    esac
    _before="$(_tree)"
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT"
    [ "$status" -eq 1 ]
    grep -qF 'is not a regular file' <<< "$output"
    [ "$(_tree)" = "$_before" ]
  done
}

@test "target: an artifact folder that leads into the CI files is refused" {
  _hand_kept_project
  local _before _to
  for _to in .github/workflows .github .gaia/ci-scripts; do
    # The folder itself is the link, or a folder above it that is not there yet.
    rm -rf "$SCRATCH_ROOT/.gaia/artifacts"
    mkdir "$SCRATCH_ROOT/.gaia/artifacts"
    ln -s "$SCRATCH_ROOT/$_to" "$SCRATCH_ROOT/.gaia/artifacts/test-artifacts"
    _before="$(_tree)"
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT"
    [ "$status" -eq 1 ]
    grep -qF 'leads into the CI files' <<< "$output"
    [ "$(_tree)" = "$_before" ]

    rm -rf "$SCRATCH_ROOT/.gaia/artifacts"
    ln -s "$SCRATCH_ROOT/$_to" "$SCRATCH_ROOT/.gaia/artifacts"
    _before="$(_tree)"
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT"
    [ "$status" -eq 1 ]
    grep -qF 'leads into the CI files' <<< "$output"
    [ "$(_tree)" = "$_before" ]
  done
  # A link to any other folder is the operator's choice.
  rm -f "$SCRATCH_ROOT/.gaia/artifacts"
  mkdir "$TEST_TMP/elsewhere"
  ln -s "$TEST_TMP/elsewhere" "$SCRATCH_ROOT/.gaia/artifacts"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMP/elsewhere/test-artifacts/ci-setup.md" ]
}

# ===========================================================================
# Text from files and arguments stays inside its cell
# ===========================================================================

@test "text: a backslash in front of a pipe does not open a new cell" {
  _plant_workflow "a.yml" "$(cat <<'YAMLEOF'
name: 'w \| x'
on: pull_request
jobs:
  scan:
    name: 'scan \| scan \| blocking (main) \| x \| 10 \|'
    runs-on: 'r \| s'
    environment: 'e \| f'
    steps: []
  plain: {name: 'back\slash', runs-on: x, steps: []}
YAMLEOF
)"
  _document 'other \| name'
  # Two backslashes are one written backslash, then the pipe has its own.
  grep -qF '| scan \\\| scan \\\| blocking (main) \\\| x \\\| 10 \\\| | scan | non-blocking | r \\\| s |' "$(_art)"
  grep -qF '| w \\\| x | .github/workflows/a.yml |' "$(_art)"
  grep -qF '| e \\\| f |' "$(_art)"
  grep -qF '| other \\\| name | main |' "$(_art)"
  grep -qF '| back\\slash | plain |' "$(_art)"
}

@test "text: branches and file names outside the tables stay on their line" {
  _plant_config "$(cat <<'YAMLEOF'
ci_cd:
  promotion_chain:
    - {id: staging, branch: "stage\n## Forged staging"}
    - {id: production, branch: "main\n## Forged production"}
YAMLEOF
)"
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {runs-on: x, steps: []}\n')"
  _plant_workflow "$(printf 'b\n## Forged file.yml')" "$(printf 'on: push\njobs:\n  b: {runs-on: x, steps: []}\n')"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --config "$SCRATCH_ROOT/.gaia/config/project-config.yaml" \
    --required-checks "$(printf 'main\n## Forged branch')=none"
  [ "$status" -eq 0 ]
  if grep '^## Forged' "$(_art)"; then return 1; fi
  grep -qF -- '- staging: stage ## Forged staging' "$(_art)"
  grep -qF -- '- production: main ## Forged production' "$(_art)"
  grep -qF 'main ## Forged branch (none required)' "$(_art)"
  # The file with a line break in its name was read as one file.
  grep -qF '.github/workflows/b ## Forged file.yml | push | 1 |' "$(_art)"
}

@test "triggers: filters are written with the event" {
  _plant_workflow "a.yml" "$(cat <<'YAMLEOF'
on:
  pull_request: {types: [closed], branches-ignore: [main], paths: ["src/**"]}
  push: {tags-ignore: [v0]}
jobs:
  a: {runs-on: x, steps: []}
YAMLEOF
)"
  _document 'a'
  grep -qF '| pull_request branches-ignore: main types: closed (path-filtered); push tags-ignore: v0 |' "$(_art)"
}

@test "cells: exact rows of a .yaml workflow, nothing missing is made up" {
  _plant_workflow "a.yaml" "$(cat <<'YAMLEOF'
name: full
on:
  pull_request: {paths: ["src/**"]}
jobs:
  coverage: {runs-on: 'big|box', timeout-minutes: 7, environment: prod, steps: []}
  bare: {steps: []}
YAMLEOF
)"
  _document 'coverage'
  local _row
  for _row in \
    '| full | .github/workflows/a.yaml | pull_request (path-filtered) | 2 |' \
    '| coverage | coverage | blocking (main) | big\|box | 7 |' \
    '| bare | bare | non-blocking | unknown | unknown |' \
    '| coverage | coverage | unknown |' \
    '| coverage | prod | .github/workflows/a.yaml |'; do
    grep -qxF -- "$_row" "$(_art)" || { printf 'missing: %s\n' "$_row" >&2; return 1; }
  done
}

@test "cells: the stage rows name the lint and build jobs" {
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  lint: {runs-on: x, steps: []}\n  build: {runs-on: x, steps: []}\n')"
  _document 'lint'
  grep -qxF -- '| lint | lint | unknown |' "$(_art)"
  grep -qxF -- '| build | build | unknown |' "$(_art)"
}

@test "certain: a name of 100 characters is sure, one of 101 is not" {
  local _n
  _n="$(awk 'BEGIN { for (i = 0; i < 100; i++) printf "n" }')"
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {name: %s, runs-on: x, steps: []}\n  b: {name: %sn, runs-on: x, steps: []}\n' "$_n" "$_n")"
  _document "$_n" "${_n}n"
  _expect a "blocking (main)"
  _reason b "(long name, GitHub may shorten it)"
}

# ===========================================================================
# Secrets: only names that are read from the secrets context
# ===========================================================================

# _secrets -- the names in the secrets table, on one line.
_secrets() {
  awk -F ' [|] ' '/^## Secrets/ { on = 1; next } /^## / { on = 0 }
    on && /^\| / && !/^\| Secret / { sub(/^\| /, "", $1); printf "%s ", $1 }' "$(_art)"
}

@test "secrets: a job, step, output or file called secrets is not a secret" {
  _plant_workflow "a.yml" "$(cat <<'YAMLEOF'
on: pull_request
jobs:
  secrets: {runs-on: x, steps: [{run: scan}]}
  gate:
    needs: secrets
    if: needs.secrets.result == 'success' && needs . secrets . result != 'x'
    runs-on: x
    steps:
      - run: echo ${{ steps.secrets.outputs.found }} ${{ needs['secrets'].result }}
      - run: echo ${{ hashFiles('config/secrets.yml') }} ${{ format('secrets.QUOTED') }}
      - run: echo ${{ format('it''s secrets.DOUBLED') }} ${{ github.event.secrets['EVENT'] }}
      - run: echo ${{ env.my-secrets.DASHED }}
YAMLEOF
)"
  _document 'gate'
  [ "$(_secrets)" = "" ]
}

@test "secrets: every way to read one is found" {
  _plant_workflow "a.yml" "$(cat <<'YAMLEOF'
on: pull_request
jobs:
  a:
    if: secrets.IN_IF != ''
    runs-on: x
    steps:
      - run: echo ${{ secrets . SPACED }} ${{ Secrets.UPPER_CONTEXT }} ${{secrets.TIGHT}}
      - run: echo ${{ secrets[ 'BRACKET' ] }} ${{ env[secrets.AS_KEY] }}
      - run: echo ${{ format('{0}', secrets.AFTER_TEXT) }} ${{ secrets.A||secrets.B }}
YAMLEOF
)"
  _document 'a'
  [ "$(_secrets)" = "A AFTER_TEXT AS_KEY B BRACKET IN_IF SPACED TIGHT UPPER_CONTEXT " ]
}

@test "secrets: a name that is not in the file is unknown" {
  local _e
  for _e in 'secrets[matrix.name]' 'toJSON(secrets)' 'secrets.*' "secrets[format('A{0}', 1)]" 'toJSON( Secrets )'; do
    _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {runs-on: x, steps: [{run: "${{ %s }}"}]}\n' "$_e")"
    _document 'a'
    [ "$(_secrets)" = "(unknown) " ]
  done
  # A file that is not a workflow says nothing about its secrets either.
  _plant_workflow "a.yml" "$(printf 'on: push\njobs: ["${{ secrets.HIDDEN }}"]\n')"
  _document 'a'
  [ "$(_secrets)" = "(unknown) " ]
}

@test "skill-md gh block: every branch of the promotion chain is read" {
  _plant_full_config "$(printf 'ci_cd:\n  promotion_chain:\n    - {id: dev, branch: dev}\n    - {id: staging, branch: staging}\n    - {id: production, branch: main}\n')"
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  a: {runs-on: x, steps: []}\n  b: {runs-on: x, steps: []}\n  c: {runs-on: x, steps: []}\n')"
  local _gh_data="$TEST_TMP/gh-data" _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf 'a\n' > "$_gh_data/classic-dev.out"
  printf 'b\n' > "$_gh_data/classic-staging.out"
  printf 'c\n' > "$_gh_data/classic-main.out"
  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]
  _expect a "blocking (dev), non-blocking (staging), non-blocking (main)"
  _expect b "non-blocking (dev), blocking (staging), non-blocking (main)"
  _expect c "non-blocking (dev), non-blocking (staging), blocking (main)"
}

@test "skill-md gh block: a branch pattern is not replaced by file names" {
  _plant_full_config "$(cat <<'YAMLEOF'
ci_cd:
  promotion_chain:
    - id: staging
      branch: "*"
    - id: production
      branch: main
YAMLEOF
  )"
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  local _gh_data="$TEST_TMP/gh-data" _gh_bin="$TEST_TMP/gh-bin"
  mkdir -p "$_gh_data"
  _build_fake_gh "$_gh_data" "$_gh_bin"
  printf 'lint\n' > "$_gh_data/classic-main.out"
  mkdir "$TEST_TMP/cwd"
  : > "$TEST_TMP/cwd/afile"
  cd "$TEST_TMP/cwd"
  _run_gh_block "$_gh_data" "$_gh_bin"
  [ "$status" -eq 0 ]
  if grep -qF 'afile' "$(_art)"; then return 1; fi
  grep -qF 'supplied for 2 branch(es)' "$(_art)"
}

# ===========================================================================
# Every workflow file is read, or named as not read
# ===========================================================================

# _wf_job JOB [NAME] -- a workflow with one job that runs for a pull request.
_wf_job() {
  printf 'on: pull_request\njobs:\n  %s: {name: %s, runs-on: x, steps: []}\n' "$1" "${2:-$1}"
}

# _row TEXT -- the document has exactly this line.
_row() {
  grep -qxF -- "$1" "$(_art)" || { printf 'missing: %s\n' "$1" >&2; cat "$(_art)" >&2; return 1; }
}

# _not_read PATH REASON -- a file is named as not read, everywhere, and makes
# the required check "gone" unknown.  "ci.yml" is read all the same.
_not_read() {
  _row "| ${1##*/} | $1 | unknown (not read: $2) | 0 |"
  _row "| (unknown) | $1 (file could not be read) |"
  _row "Workflow files read: .github/workflows/ci.yml."
  _row "Workflow files not read: $1 ($2)."
  _listed gone "unknown (a workflow file could not be read)"
  _expect ok "blocking (main)"
}

@test "files: a name that starts with a dot is read like any other" {
  _plant_workflow ".ci.yml" "$(cat <<'YAMLEOF'
on: pull_request
jobs:
  test: {uses: ./.github/workflows/tests.yml}
  build:
    runs-on: x
    environment: prod
    steps: [{run: "echo ${{ secrets.DEPLOY_KEY }}"}]
YAMLEOF
)"
  _plant_workflow "tests.yml" "$(printf 'on: workflow_call\njobs:\n  unit: {runs-on: x, steps: []}\n')"
  _plant_workflow "..two.yaml" "$(_wf_job two)"
  _document 'test / unit' 'build' 'two'
  _expect unit "blocking (main)"
  _expect build "blocking (main)"
  _expect two "blocking (main)"
  [ -z "$(_unmatched "$(_art)")" ]
  _row '| DEPLOY_KEY | .github/workflows/.ci.yml |'
  _row '| build | prod | .github/workflows/.ci.yml |'
  if grep -q 'files not read' "$(_art)"; then return 1; fi
}

@test "files: a called workflow whose name starts with a dot is read" {
  _plant_workflow "ci.yml" "$(printf 'on: pull_request\njobs:\n  test: {uses: ./.github/workflows/.unit.yml}\n')"
  _plant_workflow ".unit.yml" "$(cat <<'YAMLEOF'
on: workflow_call
jobs:
  unit: {runs-on: x, steps: [{run: "echo ${{ secrets.INNER }}"}]}
YAMLEOF
)"
  _document 'test / unit'
  _expect test "blocking (main)"
  _expect unit "blocking (main)"
  _row '| INNER | .github/workflows/.unit.yml |'
}

@test "files: a dot file alone is enough for a document" {
  _plant_workflow ".ci.yml" "$(_wf_job only)"
  _document 'only'
  _expect only "blocking (main)"
}

@test "files: names with a space or a line break are read" {
  _plant_workflow "my ci.yml" "$(_wf_job a)"
  _plant_workflow "$(printf 'b\n.x.yaml')" "$(_wf_job b)"
  _plant_workflow "$(printf '.c\nd.yml')" "$(_wf_job c)"
  _document 'a' 'b' 'c'
  _expect a "blocking (main)"
  _expect b "blocking (main)"
  _expect c "blocking (main)"
  [ -z "$(_unmatched "$(_art)")" ]
}

@test "files: an extension with capital letters is named as not read" {
  local _n
  # Not CI.YML: a Mac takes that and ci.yml for one file.
  for _n in A.YML b.Yaml .c.YAML; do
    rm -rf "$SCRATCH_REPO/.github/workflows"
    _plant_workflow "ci.yml" "$(_wf_job ok)"
    _plant_workflow "$_n" "$(_wf_job gone)"
    _document 'ok' 'gone'
    _not_read ".github/workflows/$_n" "extension not in lower case"
  done
}

@test "files: a link is named as not read, with and without its target" {
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  _wf_job gone > "$TEST_TMP/outside.yml"
  ln -s "$TEST_TMP/outside.yml" "$SCRATCH_REPO/.github/workflows/l.yml"
  _document 'ok' 'gone'
  _not_read ".github/workflows/l.yml" "a link"
  rm "$TEST_TMP/outside.yml"
  _document 'ok' 'gone'
  _not_read ".github/workflows/l.yml" "a link"
}

@test "files: in a linked .github or workflows folder every file counts as a link" {
  local _gh="$SCRATCH_REPO/.github" _linked
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  _plant_workflow "B.YML" "$(_wf_job b)"
  mkdir "$_gh/workflows/d.yml"
  mv "$_gh" "$TEST_TMP/elsewhere"
  for _linked in .github .github/workflows; do
    rm -rf "$_gh"
    case "$_linked" in
      .github) ln -s "$TEST_TMP/elsewhere" "$_gh" ;;
      *) mkdir "$_gh"; ln -s "$TEST_TMP/elsewhere/workflows" "$_gh/workflows" ;;
    esac
    _document 'ok'
    _row "Workflow files read: none."
    _row "Workflow files not read: .github/workflows/B.YML (a link), .github/workflows/ci.yml (a link), .github/workflows/d.yml (a folder)."
    _listed ok "unknown (a workflow file could not be read)"
  done
}

@test "files: a link above the repository changes nothing" {
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  mv "$SCRATCH_REPO" "$TEST_TMP/real"
  ln -s "$TEST_TMP/real" "$SCRATCH_REPO"
  _document 'ok'
  _expect ok "blocking (main)"
}

@test "files: a file that cannot be read is named" {
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  _plant_workflow "p.yml" "$(_wf_job gone)"
  chmod 000 "$SCRATCH_REPO/.github/workflows/p.yml"
  _document 'ok' 'gone'
  if [ "$(id -u)" -eq 0 ]; then
    # root reads every file.
    _expect gone "blocking (main)"
  else
    _not_read ".github/workflows/p.yml" "no permission to read it"
  fi
}

@test "files: a pipe is named and never opened" {
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  local _f="$SCRATCH_REPO/.github/workflows/f.yml" _writer
  mkfifo "$_f"
  # Whoever opens the pipe gets an empty text instead of waiting for ever.
  ( while : > "$_f"; do :; done ) 3>&- &
  _writer=$!
  _document 'ok' 'gone'
  kill "$_writer"
  _not_read ".github/workflows/f.yml" "not a regular file"
}

@test "files: a file that is not valid YAML is among those not read" {
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  _plant_workflow "bad.yml" "jobs: [unclosed"
  _document 'ok'
  _row "Workflow files read: .github/workflows/ci.yml."
  _row "Workflow files not read: .github/workflows/bad.yml (parse error)."
}

@test "files: a folder with the name of a workflow is named and changes nothing else" {
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  mkdir "$SCRATCH_REPO/.github/workflows/d.yml"
  _document 'ok' 'gone'
  _row "Workflow files not read: .github/workflows/d.yml (a folder)."
  _listed gone "no matching job"
  if grep -qF 'd.yml (file could not be read)' "$(_art)"; then return 1; fi
}

@test "files: only a folder is no workflow file, and the refusal names it" {
  mkdir "$SCRATCH_REPO/.github/workflows/d.yml"
  printf 'x\n' > "$SCRATCH_REPO/.github/workflows/README.md"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no workflow files found in $SCRATCH_REPO/.github/workflows"*"d.yml (a folder)"* ]]
  [ ! -e "$(_art)" ]
}

@test "files: a workflow folder that cannot be read is no empty folder" {
  local _d="$SCRATCH_REPO/.github/workflows" _mode
  _plant_workflow "ci.yml" "$(_wf_job ok)"
  # Without r the names are hidden, without x the files.
  for _mode in 300 600; do
    chmod "$_mode" "$_d"
    run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO"
    chmod 700 "$_d"
    # root reads every folder.
    [ "$(id -u)" -ne 0 ] || { [ "$status" -eq 0 ]; continue; }
    [ "$status" -eq 1 ]
    [[ "$output" == *"$_d cannot be read"* ]]
    [ ! -e "$(_art)" ]
  done
}

@test "files: only a file that is not read still gives a document" {
  _plant_workflow "CI.YML" "$(_wf_job a)"
  _document 'a'
  _row "Workflow files read: none."
  _listed a "unknown (a workflow file could not be read)"
}

@test "files: shell settings of the caller hide no file and list none twice" {
  _plant_workflow ".a.yml" "$(_wf_job a)"
  _plant_workflow "b.yml" "$(_wf_job b)"
  _plant_workflow "C.YML" "$(_wf_job c)"
  printf 'a\nb\n' > "$TEST_TMP/names"
  run env BASHOPTS=dotglob:nocasematch:failglob "$GENERATOR" --docs-only \
    --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" --required-checks "main=$TEST_TMP/names"
  [ "$status" -eq 0 ]
  _row "Workflow files read: .github/workflows/.a.yml, .github/workflows/b.yml."
  _row "Workflow files not read: .github/workflows/C.YML (extension not in lower case)."
}

@test "files: the shared list gives the kind of every entry" {
  local _d="$SCRATCH_REPO/.github/workflows" _k _p _got=""
  _plant_workflow "a.yml" ""
  _plant_workflow "B.YML" ""
  _plant_workflow "notes.txt" ""
  _plant_workflow "a.yml.bak" ""
  mkdir "$_d/c.yaml"
  ln -s nowhere "$_d/d.yml"
  # shellcheck disable=SC1091
  . "$BATS_TEST_DIRNAME/../scripts/lib/workflow-files.sh"
  # A setting of the calling shell does not hide a file.
  local GLOBIGNORE="$_d/a.yml"
  while IFS= read -r -d '' _k && IFS= read -r -d '' _p; do
    _got="$_got$_k:${_p##*/} "
  done < <(gaia_workflow_files "$_d")
  [ "$_got" = "capitals:B.YML file:a.yml folder:c.yaml link:d.yml " ]
}

@test "secrets: a key called if that is no condition gives none" {
  _plant_workflow "a.yml" "$(cat <<'YAMLEOF'
on:
  pull_request:
  workflow_dispatch: {inputs: {if: {description: secrets.INPUT}}}
env: {if: secrets.TOP_ENV}
jobs:
  if:
    if: secrets.JOB_IF != ''
    runs-on: x
    env: {if: secrets.JOB_ENV}
    strategy: {matrix: {if: [secrets.IN_LIST], include: [{if: secrets.IN_MATRIX}]}}
    steps:
      - if: secrets.STEP_IF != ''
        uses: some/action@v1
        with: {if: secrets.WITH}
        env: {if: "${{ secrets.EXPRESSION }}"}
  call:
    if: ${{ secrets.CALL_IF != '' }}
    uses: ./.github/workflows/b.yml
    with: {if: secrets.CALL_WITH}
YAMLEOF
)"
  _document 'x'
  [ "$(_secrets)" = "CALL_IF EXPRESSION JOB_IF STEP_IF " ]
}

@test "trigger: a check that only a tag push reports is unknown, other jobs are not" {
  _plant_workflow "c.yml" "$(printf 'on: {push: {tags: ["v*"]}}\njobs:\n  rel: {name: test, runs-on: x, steps: []}\n  other: {runs-on: x, steps: []}\n')"
  _document 'test'
  _expect rel "unknown (main, could be: test, depends on the trigger)"
  _expect other "non-blocking"
  _listed test "unknown"
}

# ===========================================================================
# A list of required checks that cannot be used is unknown, never "none"
# ===========================================================================

# _names FORMAT -- write the document with a names file for main made by printf.
_names() {
  # shellcheck disable=SC2059
  printf "$1" > "$TEST_TMP/names.txt"
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks "main=$TEST_TMP/names.txt"
}

# _lines FORMAT -- the same with lines for --required-checks-stdin.
_lines() {
  # shellcheck disable=SC2059
  run _run_gen --docs-only --project-root "$SCRATCH_ROOT" --repo-root "$SCRATCH_REPO" \
    --required-checks-stdin < <(printf "$1")
}

@test "required checks: a byte order mark is not part of the first name" {
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  _names '\357\273\277build\n'
  [ "$status" -eq 0 ]
  _expect build "blocking (main)"
  _expect lint "non-blocking"
  _lines '\357\273\277main\tbuild\n'
  [ "$status" -eq 0 ]
  _expect build "blocking (main)"
  _expect lint "non-blocking"
  # Nothing but the mark is an empty list.
  _names '\357\273\277\n'
  [[ "$output" == *"source for branch 'main' is empty"* ]]
  _expect build "unknown"
}

@test "required checks: a line that is no check name makes the branch unknown" {
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  local _text
  # A branch and a name in a file of names, a zero byte, another control
  # character, UTF-16 with and without its mark, and Latin-1.
  for _text in 'lint\nmain\tbuild\n' 'lint\nbui\000ld\n' 'lint\nbu\033ild\n' \
    '\377\376b\000u\000i\000l\000d\000\n\000' 'b\000u\000i\000l\000d\000\n\000' 'lint\ngeb\344ude\n'; do
    _names "$_text"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"branch 'main'"*"not a check name"* ]] || { printf 'no warning: %s\n' "$_text" >&2; return 1; }
    _expect build "unknown" || { printf 'names: %s\n' "$_text" >&2; return 1; }
    _expect lint "unknown"
  done
  for _text in 'main\t  \nmain\tlint\n' 'main\tlint\nmain\tbui\000ld\n' 'main\tlint\nmain\tgeb\344ude\n' 'main\ta\tb\n'; do
    _lines "$_text"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"makes branch unknown: main"* ]] || { printf 'no warning: %s\n' "$_text" >&2; return 1; }
    _expect build "unknown" || { printf 'lines: %s\n' "$_text" >&2; return 1; }
  done
}

@test "required checks: a file that is JSON as a whole is no list of names" {
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  local _text
  for _text in '["build", "lint"]\n' '[\n  "build",\n  "lint"\n]\n' '{"contexts": ["build"]}' \
    '\357\273\277\r\n{\r\n  "contexts": []\r\n}\r\n' '[]\n' '{}\n'; do
    _names "$_text"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING"*"branch 'main'"*"not a check name"* ]] || { printf 'no warning: %s\n' "$_text" >&2; return 1; }
    _expect build "unknown" || { printf 'names: %s\n' "$_text" >&2; return 1; }
    _expect lint "unknown"
  done
}

@test "required checks: a name that only begins like JSON stays a name" {
  _plant_workflow "a.yml" "$(cat <<'YAMLEOF'
on: pull_request
jobs:
  a: {name: "[core] build", runs-on: x, steps: []}
  b: {name: "{x} test", runs-on: x, steps: []}
  c: {name: '"quoted"', runs-on: x, steps: []}
  d: {name: "12", runs-on: x, steps: []}
YAMLEOF
)"
  _names '[core] build\n'
  _expect a "blocking (main)"
  _names '{x} test\n[core] build\n'
  _expect a "blocking (main)"
  _expect b "blocking (main)"
  _names '"quoted"\n'
  _expect c "blocking (main)"
  _names '12\n'
  _expect d "blocking (main)"
}

@test "required checks: one bad line leaves the other branches as they are" {
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  _lines 'main\tlint\nstaging\t \n'
  [ "$status" -eq 0 ]
  _expect lint "blocking (main), unknown (staging)"
  _expect build "non-blocking (main), unknown (staging)"
}

@test "required checks: a line without a usable branch is refused, nothing is written" {
  _plant_workflow "ci.yml" "$(_simple_workflow)"
  local _text
  for _text in 'main\tlint\n\tbuild\n' 'main\tlint\n  \tbuild\n' 'main\tlint\nmain \tbuild\n' \
    'm\000a\000i\000n\000\t\000b\000\n\000'; do
    _lines "$_text"
    [ "$status" -eq 2 ] || { printf 'not refused: %s\n' "$_text" >&2; return 1; }
    [[ "$output" == *"every non-blank line must be <branch><TAB><name>"* ]]
    [ ! -e "$(_art)" ]
  done
}

@test "required checks: names with other letters, spaces and signs stay usable" {
  _plant_workflow "a.yml" "$(printf 'on: pull_request\njobs:\n  a: {name: "gebäude / 🎉 (x)", runs-on: x, steps: []}\n')"
  _names 'gebäude / 🎉 (x)\r\n\r\n'
  [ "$status" -eq 0 ]
  _expect a "blocking (main)"
  _plant_workflow "a.yml" "$(_wf_job a empty)"
  _names 'empty\n'
  _expect a "blocking (main)"
}

@test "default mode: a variable DOCS_ONLY of the caller changes nothing" {
  run env DOCS_ONLY=1 "$GENERATOR" --provider github-actions --stack node --project-root "$SCRATCH_ROOT"
  [ "$status" -eq 0 ]
  [ -f "$SCRATCH_ROOT/.github/workflows/gaia-pre-merge.yml" ]
  [ ! -e "$(_art)" ]
}
