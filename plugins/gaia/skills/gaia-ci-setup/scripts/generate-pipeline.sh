#!/usr/bin/env bash
# generate-pipeline.sh — deterministic CI workflow generator for /gaia-ci-setup
#
# Deterministic CI workflow generator for /gaia-ci-setup Step 8. Replaces
# the prior LLM-only authoring path so a headless YOLO `/gaia-ci-setup`
# invocation can actually produce a runnable workflow file (rather than
# leaving the exit-1 stub init's `generate-ci-scaffold.sh` emits).
#
# Reads the active test-environment.yaml + project-config.yaml to learn
# which stack the project uses, then emits a stack-aware GitHub Actions
# `gaia-pre-merge.yml` whose pre-merge gates ACTUALLY RUN something
# instead of `exit 1`.
#
# Multi-stack mode: when --config points to a project config with two or
# more stacks[], the generator produces:
#   1. selective-tests.yml — affected-set narrowing + promotion full-suite
#   2. gaia-release.yml — per-component release workflow
#   3. Vendored engine scripts under .gaia/ci-scripts/ with drift manifest
# Single-stack mode is preserved (gaia-pre-merge.yml only, no regression).
#
# Currently supports: github-actions on python/node/go/jvm. Other providers
# (gitlab-ci/circleci/jenkins/azure-pipelines/bitbucket-pipelines) fall
# through with a clear message naming the supported set + pointing the
# operator at the init-generated stub for hand-editing.
#
# Usage:
#   generate-pipeline.sh --provider <ci> --stack <stack> --project-root <dir>
#   generate-pipeline.sh --provider <ci> --config <config> --project-root <dir>
#
# Exit codes:
#   0  workflow written (or no-op when already correct)
#   1  unsupported provider / missing inputs
#   2  argument error

set -euo pipefail
LC_ALL=C
export LC_ALL

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Root-level scripts directory (the existing engine scripts)
_ENGINE_SCRIPTS_DIR="$(cd "$_SCRIPT_DIR/../../../scripts" && pwd)"

SCRIPT_NAME="gaia-ci-setup/generate-pipeline.sh"
_log()  { printf 'INFO: %s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
_warn() { printf 'WARNING: %s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
_die()  { printf 'ERROR: %s: %s\n' "$SCRIPT_NAME" "$1" >&2; exit "${2:-2}"; }

# ---------------------------------------------------------------------------
# _names_docs_only ARGS... — whether --docs-only stands anywhere in a call, also
# in the place of a value or misspelled at its end.  Looks at the words only.
# ---------------------------------------------------------------------------
_names_docs_only() {
  local _a
  for _a in "$@"; do
    case "$_a" in --docs-only*) return 0 ;; esac
  done
  return 1
}

# _refuse_when_docs_only — the second lock.  Every function that writes pipeline
# files calls it directly before its first write.  It reads the call itself, not
# what a parser made of it.
_refuse_when_docs_only() {
  if _names_docs_only ${_CALL_ARGS[@]+"${_CALL_ARGS[@]}"}; then
    _die "--docs-only is part of this call; nothing was generated" 2
  fi
}

# ---------------------------------------------------------------------------
# count_config_stacks CONFIG — count stacks[] entries in a project config.
# Output: integer count on stdout.
# ---------------------------------------------------------------------------
count_config_stacks() {
  local config="$1"
  awk '
  BEGIN { in_stacks = 0; count = 0 }
  /^stacks:/ { in_stacks = 1; next }
  in_stacks && /^[a-zA-Z_]/ { in_stacks = 0; next }
  in_stacks && /^[[:space:]]+-[[:space:]]+name:/ { count++ }
  END { print count }
  ' "$config"
}

# ---------------------------------------------------------------------------
# _read_stack_names CONFIG — read stack names from config, one per line
# ---------------------------------------------------------------------------
_read_stack_names() {
  local config="$1"
  awk '
  BEGIN { in_stacks = 0 }
  /^stacks:/ { in_stacks = 1; next }
  in_stacks && /^[a-zA-Z_]/ { in_stacks = 0; next }
  in_stacks && /^[[:space:]]+-[[:space:]]+name:/ {
    val = $0
    sub(/.*name:[[:space:]]*/, "", val)
    gsub(/^[[:space:]]+/, "", val)
    gsub(/[[:space:]]+$/, "", val)
    gsub(/^"/, "", val); gsub(/"$/, "", val)
    if (val != "") print val
  }
  ' "$config"
}

# ---------------------------------------------------------------------------
# _read_final_branch CONFIG — read the last promotion_chain[].branch value
# ---------------------------------------------------------------------------
_read_final_branch() {
  local config="$1"
  awk '
  BEGIN { in_chain = 0; branch = "" }
  /^[[:space:]]*promotion_chain:/ { in_chain = 1; next }
  in_chain && /^[a-zA-Z_]/ { in_chain = 0; next }
  in_chain && /^[[:space:]]+- id:/ { branch = "" }
  in_chain && /branch:/ {
    val = $0
    sub(/.*branch:[[:space:]]*/, "", val)
    gsub(/^[[:space:]]+/, "", val)
    gsub(/[[:space:]]+$/, "", val)
    gsub(/^"/, "", val); gsub(/"$/, "", val)
    if (val != "") branch = val
  }
  END { print (branch != "" ? branch : "main") }
  ' "$config"
}

# ---------------------------------------------------------------------------
# _generate_selective_tests CONFIG PROJECT_ROOT — emit selective-tests.yml
# Generates a config-driven selective-tests workflow that delegates to the
# existing engine scripts (selective-test-driver.sh, detect-affected.sh).
# ---------------------------------------------------------------------------
_generate_selective_tests() {
  local config="$1"
  local project_root="$2"
  local final_branch
  final_branch="$(_read_final_branch "$config")"

  local wf_dir="$project_root/.github/workflows"
  _refuse_when_docs_only
  mkdir -p "$wf_dir"
  local wf="$wf_dir/selective-tests.yml"

  local _tmp
  _tmp="$(mktemp "${wf}.XXXXXX")"
  cat > "$_tmp" <<'SELECTIVE_EOF'
# Generated by /gaia-ci-setup — multi-stack selective-tests workflow.
# Affected-set narrowing on PRs, full-suite escalation on promotion merges.
# Engine: .gaia/ci-scripts/selective-test-driver.sh chains detect-affected,
# cross-refs-walk, reconcile-stale-graph, apply-test-policy, generate-pipeline.
#
# PR-only. The pull_request event covers both legs: feature->staging PRs get
# the affected-set narrowing, and the staging->main promotion PR triggers the
# full-suite escalation (the promotion step reads
# github.event.pull_request.base.ref == final tier). No push: trigger — the
# same matrix would re-run on the post-merge commit (pure duplication on a
# squash-merge flow).
name: selective-tests
on:
  pull_request:
    branches: [main, staging]
jobs:
  plan:
    name: plan
    runs-on: ubuntu-latest
    outputs:
      matrix: ${{ steps.driver.outputs.matrix }}
      config_path: ${{ steps.cfg.outputs.config_path }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Determine trigger type
        id: trigger
        run: |
          if [[ "${{ github.event_name }}" == "pull_request" ]]; then
            echo "type=pr" >> "$GITHUB_OUTPUT"
          else
            echo "type=push" >> "$GITHUB_OUTPUT"
          fi

      - name: Resolve project config
        id: cfg
        run: |
          rel=".gaia/config/project-config.yaml"
          ci_slice=".gaia/ci-config.yaml"
          config_path=""
          location=""

          if [[ -n "${GAIA_CONFIG:-}" && -f "${GAIA_CONFIG}" ]]; then
            config_path="${GAIA_CONFIG}"; location="env:GAIA_CONFIG"
          elif [[ -f "${ci_slice}" ]]; then
            config_path="${ci_slice}"; location="ci-slice"
          elif [[ -n "${CLAUDE_PROJECT_ROOT:-}" && -f "${CLAUDE_PROJECT_ROOT}/${rel}" ]]; then
            config_path="${CLAUDE_PROJECT_ROOT}/${rel}"; location="env:CLAUDE_PROJECT_ROOT"
          else
            dir="$PWD"
            while :; do
              if [[ -f "${dir}/${rel}" ]]; then
                config_path="${dir}/${rel}"
                [[ "$dir" == "$PWD" ]] && location="checkout-root" || location="parent:${dir}"
                break
              fi
              [[ "$dir" == "/" || -z "$dir" ]] && break
              dir="$(dirname -- "$dir")"
            done
          fi

          if [[ -n "$config_path" ]]; then
            echo "found=true" >> "$GITHUB_OUTPUT"
            echo "config_path=${config_path}" >> "$GITHUB_OUTPUT"
            if [[ "$location" == "checkout-root" || "$location" == "ci-slice" || "$location" == "env:GAIA_CONFIG" ]]; then
              echo "[selective-tests] project config: ${config_path} (${location})"
            else
              echo "::warning::selective-tests: project config found via ${location} at ${config_path} (not the checkout root). Selective tests will run; if you expected the empty-matrix branch, check your checkout layout."
            fi
          else
            echo "found=false" >> "$GITHUB_OUTPUT"
            echo "config_path=${rel}" >> "$GITHUB_OUTPUT"
            echo "[selective-tests] no project config found — emitting empty matrix."
          fi

      - name: Determine promotion event
        id: promotion
        run: |
SELECTIVE_EOF

  # Append the promotion step with the final branch interpolated.
  # This block is written separately because it contains a shell variable.
  cat >> "$_tmp" <<SELECTIVE_PROMO_EOF
          config_path="\${{ steps.cfg.outputs.config_path }}"
          final_branch="${final_branch}"
          base="\${{ github.event.pull_request.base.ref || github.ref_name }}"
          if [[ "\$base" == "\$final_branch" ]]; then
            echo "is_promotion=true" >> "\$GITHUB_OUTPUT"
          else
            echo "is_promotion=false" >> "\$GITHUB_OUTPUT"
          fi
SELECTIVE_PROMO_EOF

  cat >> "$_tmp" <<'SELECTIVE_REST_EOF'

      - name: Collect changed files
        id: changes
        run: |
          if [[ "${{ github.event_name }}" == "pull_request" ]]; then
            git diff --name-only "${{ github.event.pull_request.base.sha }}" "${{ github.sha }}" > changed-files.txt
          else
            git diff --name-only "${{ github.event.before }}" "${{ github.sha }}" > changed-files.txt
          fi
          echo "files=changed-files.txt" >> "$GITHUB_OUTPUT"

      - name: Run selective-test-driver
        id: driver
        run: |
          config_path="${{ steps.cfg.outputs.config_path }}"
          if [[ "${{ steps.cfg.outputs.found }}" != "true" ]]; then
            echo "[NOTICE] selective-tests: no project-config found — emitting empty matrix"
            echo "matrix={\"include\":[]}" >> "$GITHUB_OUTPUT"
            exit 0
          fi
          driver_extra=()
          if [[ "${{ steps.promotion.outputs.is_promotion }}" == "true" ]]; then
            driver_extra+=(--event promotion-push)
          fi
          matrix_json="$(.gaia/ci-scripts/selective-test-driver.sh \
            --config "$config_path" \
            --trigger "${{ steps.trigger.outputs.type }}" \
            "${driver_extra[@]}" \
            --files-from "${{ steps.changes.outputs.files }}")"
          echo "matrix=${matrix_json}" >> "$GITHUB_OUTPUT"

  test:
    name: test (${{ matrix.stack }})
    needs: plan
    if: needs.plan.outputs.matrix != '{"include":[]}' && needs.plan.outputs.matrix != ''
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix: ${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - uses: actions/checkout@v4

      - name: Run stack tests
        run: |
          config_path="${{ needs.plan.outputs.config_path }}"
          [[ -n "$config_path" ]] || config_path=".gaia/config/project-config.yaml"
          .gaia/ci-scripts/run-stack-tests.sh \
            --config "$config_path" \
            "${{ matrix.stack }}"
SELECTIVE_REST_EOF

  mv "$_tmp" "$wf"
  _log "wrote $wf (multi-stack selective-tests)"
}

# ---------------------------------------------------------------------------
# _generate_release_workflow CONFIG PROJECT_ROOT — emit gaia-release.yml
# Per-component release scoped to the affected component set.
# ---------------------------------------------------------------------------
_generate_release_workflow() {
  local config="$1"
  local project_root="$2"

  local wf_dir="$project_root/.github/workflows"
  _refuse_when_docs_only
  mkdir -p "$wf_dir"
  local wf="$wf_dir/gaia-release.yml"

  local _tmp
  _tmp="$(mktemp "${wf}.XXXXXX")"

  # Read stack names for documentation in the workflow
  local stack_names
  stack_names="$(_read_stack_names "$config" | tr '\n' ',' | sed 's/,$//')"

  cat > "$_tmp" <<RELEASE_EOF
# Generated by /gaia-ci-setup — per-component release workflow.
# Scopes version-bump and release to affected components only.
# Components: ${stack_names}
name: gaia-release
on:
  workflow_dispatch:
    inputs:
      mode:
        description: "prepare or publish"
        required: true
        default: prepare
        type: choice
        options:
          - prepare
          - publish
      component:
        description: "Component to release (blank = all affected)"
        required: false
        type: string
      sprint_id:
        description: "Sprint to release (concurrent mode only; blank = legacy flow)"
        required: false
        type: string
jobs:
  plan:
    name: Determine affected components
    runs-on: ubuntu-latest
    outputs:
      matrix: \${{ steps.resolve.outputs.matrix }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Resolve affected components
        id: resolve
        run: |
          config_path=".gaia/config/project-config.yaml"
          if [[ -f ".gaia/ci-config.yaml" ]]; then
            config_path=".gaia/ci-config.yaml"
          fi
          component="\${{ github.event.inputs.component }}"
          if [[ -n "\$component" ]]; then
            echo "matrix={\"include\":[{\"stack\":\"\$component\"}]}" >> "\$GITHUB_OUTPUT"
          else
            # Use the affected-set detector to scope the release
            affected="\$(.gaia/ci-scripts/detect-affected.sh \\
              --config "\$config_path" \\
              --event promotion-push)"
            matrix="\$(echo "\$affected" | .gaia/ci-scripts/generate-pipeline.sh \\
              --config "\$config_path")"
            echo "matrix=\$matrix" >> "\$GITHUB_OUTPUT"
          fi

  release:
    name: release (\${{ matrix.stack }})
    needs: plan
    if: needs.plan.outputs.matrix != '{"include":[]}' && needs.plan.outputs.matrix != ''
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix: \${{ fromJSON(needs.plan.outputs.matrix) }}
    steps:
      - uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Release component
        env:
          SPRINT_ID: \${{ github.event.inputs.sprint_id }}
        run: |
          # TODO(operator): wire your release command here — e.g.
          # version-bump.js scoped to \${{ matrix.stack }}, or
          # your project's release tooling. The lines below are
          # scaffolding placeholders that do nothing.
          echo "Releasing component: \${{ matrix.stack }}"
          echo "Mode: \${{ github.event.inputs.mode }}"
          if [ -n "\$SPRINT_ID" ]; then
            echo "Sprint: \$SPRINT_ID"
          fi
RELEASE_EOF

  mv "$_tmp" "$wf"
  _log "wrote $wf (per-component release)"
}

# ---------------------------------------------------------------------------
# _vendor_engine_scripts CONFIG PROJECT_ROOT — vendor engine scripts to
# .gaia/ci-scripts/ with a sha256 drift manifest.
# ---------------------------------------------------------------------------
_vendor_engine_scripts() {
  local config="$1"
  local project_root="$2"

  local target_dir="$project_root/.gaia/ci-scripts"
  _refuse_when_docs_only
  mkdir -p "$target_dir"

  # List of engine scripts to vendor (relative to _ENGINE_SCRIPTS_DIR)
  local scripts
  scripts="selective-test-driver.sh
detect-affected.sh
generate-pipeline.sh
cross-refs-walk.sh
reconcile-stale-graph.sh
apply-test-policy.sh
run-stack-tests.sh
run-with-retry.sh
gen-ci-config.sh"

  local manifest="$target_dir/MANIFEST.sha256"
  : > "$manifest"

  local script_name src dst
  while IFS= read -r script_name; do
    [ -z "$script_name" ] && continue
    src="$_ENGINE_SCRIPTS_DIR/$script_name"
    dst="$target_dir/$script_name"
    if [ -f "$src" ]; then
      cp "$src" "$dst"
      chmod +x "$dst"
      # Compute sha256 for drift detection
      local hash
      hash="$(shasum -a 256 "$src" | cut -d' ' -f1)"
      printf '%s  %s\n' "$hash" "$script_name" >> "$manifest"
    fi
  done <<EOF
$scripts
EOF

  # Also vendor the lib/ directory if it exists (resolve-file-to-stack.sh etc.)
  if [ -d "$_ENGINE_SCRIPTS_DIR/lib" ]; then
    mkdir -p "$target_dir/lib"
    local lib_file
    for lib_file in "$_ENGINE_SCRIPTS_DIR"/lib/*.sh; do
      [ -f "$lib_file" ] || continue
      local lib_name
      lib_name="$(basename "$lib_file")"
      cp "$lib_file" "$target_dir/lib/$lib_name"
      chmod +x "$target_dir/lib/$lib_name"
      local hash
      hash="$(shasum -a 256 "$lib_file" | cut -d' ' -f1)"
      printf '%s  %s\n' "$hash" "lib/$lib_name" >> "$manifest"
    done
  fi

  _log "wrote engine scripts to $target_dir ($(wc -l < "$manifest" | tr -d ' ') files)"
}

# ---------------------------------------------------------------------------
# Arg parsing — extended to support --config for multi-stack detection.
# Wrapped in a function for sourced-mode testability.
# ---------------------------------------------------------------------------
_parse_args() {
  DOCS_ONLY=0
  PROVIDER=""
  STACK=""
  PROJECT_ROOT=""
  CONFIG=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --provider)     PROVIDER="${2:-}"; shift 2 ;;
      --stack)        STACK="${2:-}"; shift 2 ;;
      --project-root) PROJECT_ROOT="${2:-}"; shift 2 ;;
      --config)       CONFIG="${2:-}"; shift 2 ;;
      -h|--help)
        cat <<EOF
$SCRIPT_NAME — deterministic CI workflow generator for /gaia-ci-setup Step 8

Usage:
  $0 --provider <ci> --stack <stack> --project-root <dir>
  $0 --provider <ci> --config <config> --project-root <dir>

Supported providers: github-actions
Supported stacks (single-stack mode): python, node, go, jvm

When --config points to a project config with 2+ stacks, generates the
multi-stack selective-tests workflow, per-component release workflow, and
vendors engine scripts under .gaia/ci-scripts/.

Single-stack configs (or explicit --stack) produce only gaia-pre-merge.yml.
EOF
        exit 0 ;;
      *) _die "unknown flag: $1" ;;
    esac
  done
}

# ---------------------------------------------------------------------------
# _generate_single_stack — the original single-stack gaia-pre-merge.yml path
# ---------------------------------------------------------------------------
_generate_single_stack() {
  [ -n "$PROVIDER" ]     || _die "--provider required (try: github-actions)"
  [ -n "$STACK" ]        || _die "--stack required (try: python, node, go, jvm)"
  [ -n "$PROJECT_ROOT" ] || _die "--project-root required"
  [ -d "$PROJECT_ROOT" ] || _die "project root does not exist: $PROJECT_ROOT"

  if [ "$PROVIDER" != "github-actions" ]; then
    _warn "provider '$PROVIDER' is not yet supported by the deterministic generator (supported: github-actions)"
    _warn "the init-generated stub remains in place; hand-edit it via /gaia-ci-setup interactive mode"
    exit 1
  fi

  case "$STACK" in
    python|node|go|jvm) : ;;
    *) _warn "stack '$STACK' is not yet supported by the deterministic generator (supported: python, node, go, jvm)"
       _warn "the init-generated stub remains in place; hand-edit it via /gaia-ci-setup interactive mode"
       exit 1 ;;
  esac

  local WORKFLOW="$PROJECT_ROOT/.github/workflows/gaia-pre-merge.yml"
  _refuse_when_docs_only
  mkdir -p "$(dirname "$WORKFLOW")"

  # Refuse to overwrite a workflow that already exists AND lacks the
  # init-stub marker line (operators may have customised it).
  if [ -f "$WORKFLOW" ] && ! grep -qF 'GAIA pre-merge gate is not yet configured' "$WORKFLOW"; then
    _warn "$WORKFLOW already exists and does not contain the init-stub marker — refusing to overwrite (use /gaia-ci-setup --regenerate to force)"
    exit 0
  fi

  local _run_block
  case "$STACK" in
    python)
      _run_block='      - uses: actions/setup-python@v5
        with:
          python-version: "3.x"
      - name: Install
        run: |
          python -m pip install --upgrade pip
          if [ -f pyproject.toml ]; then pip install -e ".[dev]" || pip install .; fi
          if [ -f requirements.txt ]; then pip install -r requirements.txt; fi
          if [ -f requirements-dev.txt ]; then pip install -r requirements-dev.txt; fi
      - name: Test
        run: |
          if command -v pytest >/dev/null; then pytest -q; else python -m unittest discover -v; fi'
      ;;
    node)
      _run_block='      - uses: actions/setup-node@v4
        with:
          node-version: "20"
      - name: Install
        run: |
          if [ -f pnpm-lock.yaml ]; then npm install -g pnpm && pnpm install --frozen-lockfile
          elif [ -f yarn.lock ]; then yarn install --frozen-lockfile
          else npm ci || npm install; fi
      - name: Test
        run: |
          if [ -f pnpm-lock.yaml ]; then pnpm test
          elif [ -f yarn.lock ]; then yarn test
          else npm test; fi'
      ;;
    go)
      _run_block='      - uses: actions/setup-go@v5
        with:
          go-version: stable
      - name: Build
        run: go build ./...
      - name: Test
        run: go test -v ./...'
      ;;
    jvm)
      _run_block='      - uses: actions/setup-java@v4
        with:
          distribution: temurin
          java-version: "17"
      - name: Test
        run: |
          if [ -f pom.xml ]; then mvn -B test
          elif [ -f build.gradle ] || [ -f build.gradle.kts ]; then ./gradlew test || gradle test
          else echo "no maven/gradle marker found" >&2; exit 1; fi'
      ;;
  esac

  # Atomic write via tempfile + mv.
  local _tmp
  _tmp="$(mktemp "${WORKFLOW}.XXXXXX")"
  cat > "$_tmp" <<EOF
# Generated by /gaia-ci-setup.
# Pre-merge quality gate — runs the project's test suite on every pull
# request against main / staging. Hand-edits are preserved on re-run UNLESS
# the file still carries the init-stub marker (the prior no-op placeholder
# /gaia-init seeds); in that case /gaia-ci-setup regenerates this workflow
# without prompting. Customise the matrix or add lint steps in the
# sibling \`gaia-pre-merge.user-steps.yml\` companion (preserved verbatim
# on regeneration).
name: gaia-pre-merge
on:
  pull_request:
    branches: [main, staging]
jobs:
  gaia-gates:
    name: GAIA pre-merge gates
    runs-on: ubuntu-latest
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@v4
$_run_block
EOF
  mv "$_tmp" "$WORKFLOW"

  _log "wrote $WORKFLOW (stack=$STACK, provider=$PROVIDER)"
}

# ---------------------------------------------------------------------------
# Docs-only helpers
# ---------------------------------------------------------------------------

# _check_yq — verify mikefarah yq v4 is available. Exit 1 if not.
_check_yq() {
  command -v yq >/dev/null 2>&1 || \
    _die "yq (mikefarah/yq v4) is required for --docs-only" 1
  local _ver
  _ver="$(yq --version 2>&1 || true)"
  # Reject kislyuk (Python) yq
  case "$_ver" in *kislyuk*|*pip*) _die "yq (mikefarah/yq v4) is required for --docs-only; found Python yq" 1 ;; esac
  local _major
  _major="$(printf '%s\n' "$_ver" | sed -n 's/.*[^0-9]\([0-9][0-9]*\)\.[0-9].*/\1/p' | head -1)"
  [ -n "$_major" ] || _die "yq (mikefarah/yq v4) is required for --docs-only; could not parse version from: $_ver" 1
  [ "$_major" -ge 4 ] 2>/dev/null || _die "yq (mikefarah/yq v4) is required for --docs-only; found major version $_major" 1
}

# _check_jq — verify jq is available.  Exit 1 if not.
_check_jq() {
  command -v jq >/dev/null 2>&1 || \
    _die "jq is required for --docs-only" 1
}

# ---------------------------------------------------------------------------
# jq program that builds the data model and renders ci-setup.md.
# Input: { workflows: [{file,rel,data,error?,unread?}...], unread says why,
#           required_checks: [{branch,state,names,workflows,apps}...],
#           promo_chain: [...], folders: ["<path>"...] }
# Output: the full markdown document as a string.
# ---------------------------------------------------------------------------
# shellcheck disable=SC2016
read -r -d '' _JQ_DOCS_ONLY <<'JQEOF' || true
def esc: gsub("\\\\";"\\\\") | gsub("[|]";"\\|") | gsub("\r";" ") | gsub("\n";" ") | gsub("[`]";"\\`");

def has_expr: test("\\$\\{\\{");

# One ${{ }} expression.  Quoted text inside it may contain braces.
def expr_re: "\\$\\{\\{(?:'[^']*'|[^'])*?\\}\\}";

# Check-name patterns are strings with two wildcard characters:
#   \u0001  an expression that cannot be resolved here; it may be empty
#   \u0002  text that is only known in the run (matrix values, inner job names)
# A pattern only finds a required check worth naming next to "unknown".  It
# never decides a status.
def to_pattern:
  gsub(expr_re; "\u0001") | gsub("\\$\\{\\{[\\s\\S]*"; "\u0001");

def re_esc: gsub("(?<c>[\\\\.^$|?*+(){}\\[\\]])"; "\\" + .c);

def squash: gsub("\\s+"; " ") | gsub("^ | $"; "");

# Names with the same key differ at most in case and spaces.
def key: squash | ascii_downcase;
def trim: gsub("^\\s+|\\s+$"; "");

# matches_pattern($p) -- the check name in . fits the pattern as a whole.
def matches_pattern($p):
  ($p | squash | re_esc |
   # An empty expression also leaves one of the spaces around it, or none.
   gsub("(?<a> ?)\u0001+(?<b> ?)"; "(?:" + .a + ".+" + .b + "| ?)") |
   gsub("\u0002"; ".+") | "^" + . + "$") as $re |
  # A pattern that takes too long to compare gives no hint.
  squash | (try test($re) catch false);

def env_name:
  if type == "string" then .
  elif type == "object" then (.name // "unknown" | tostring)
  else "unknown"
  end;

# A list, or one value written without a list, as text.
def name_list: if type == "array" then map(tostring) | join(", ") else tostring end;

def trigger_desc:
  if . == null then "unknown"
  elif type == "string" then .
  elif type == "array" then map(tostring) | join(", ")
  elif type == "object" then
    [to_entries[] |
     .key as $e | .value as $c |
     if $c == null or $c == true then $e
     elif ($c | type) == "object" then
       ([$e] +
        (if $c.branches then ["[" + ($c.branches | name_list) + "]"]
         else [] end) +
        (if $c.tags then ["tags: " + ($c.tags | name_list)]
         else [] end) +
        [("branches-ignore", "tags-ignore", "types") as $k |
         select($c[$k] != null) | $k + ": " + ($c[$k] | name_list)] +
        (if ($c | has("paths")) or ($c | has("paths-ignore")) then ["(path-filtered)"]
         else [] end)
       ) | join(" ")
     else $e end
    ] | join("; ")
  else "unknown" end;

def word_match(w):
  [splits("[^a-zA-Z0-9]+") | select(length > 0)] | map(ascii_downcase) | any(. == w or . == (w + "s"));

# A matrix value as GitHub writes it in a check name (3.10 is the number 3.1).
def matrix_value: if type == "number" then . + 0 | tostring else tostring end;

# ---- Matrix values that are fixed in the file ---------------------------------

def is_ascii: explode | all(. < 128);
def is_scalar: type != "object" and type != "array";

# Every number under . is written in the file the way GitHub shows it, or with
# zeros at the end of its decimals.  $raw is the same part of the file with its
# numbers as text: 1_000 is a number for yq and a text for GitHub.
def plain_numbers($raw):
  . as $v |
  all(paths(type == "number"); . as $p |
    $raw | getpath($p) | tostring |
    test("^(0|-?[1-9][0-9]{0,8})(\\.[0-9]{1,5})?$"));

# Whether GitHub calls . and $other equal: text without regard to case.
def same_value($other):
  if type == "string" then ascii_downcase == ($other | ascii_downcase) else . == $other end;

# Every combination of a matrix, as {named, extra}: lists of {key, value} in the
# order in which GitHub joins the values of a check name.  extra holds values an
# include entry adds to a combination; they are not part of its name.  Gives
# null for every form that is not listed here:
#   - keys with a list of texts, numbers, booleans or empty values
#   - exclude entries that use only those keys
#   - include entries with such values, with or without those keys
#   - no expression, and at most 256 combinations, as GitHub allows
def fixed_combinations($raw):
  if type != "object" or (tostring | has_expr) or (plain_numbers($raw) | not) then null
  else
    (to_entries | map(select(.key != "include" and .key != "exclude"))) as $dims |
    ([$dims[].key | ascii_downcase]) as $lower |
    (if has("include") then .include else [] end) as $include |
    (if has("exclude") then .exclude else [] end) as $exclude |
    # An entry of include or exclude uses the keys as the lists write them, and
    # compares a value only with values of the same type.
    def entry_ok:
      type == "object" and length > 0 and all(.[]; is_scalar) and
      ([keys[] | ascii_downcase] | length == (unique | length)) and
      all(to_entries[]; . as $e |
        ([$dims[] | select(.key == $e.key)] | first) as $d |
        if $d == null then (.key | ascii_downcase) as $k | $lower | any(. == $k) | not
        else all($d.value[], $e.value; type == ($e.value | type) and (type != "string" or is_ascii))
        end);
    if ($lower | length != (unique | length)) or
       (all($dims[]; .value | type == "array" and length > 0 and all(.[]; is_scalar)) | not) or
       ($include | type) != "array" or ($exclude | type) != "array" or
       (all($include[], $exclude[]; entry_ok) | not) or
       any($exclude[] | keys[]; . as $k | $dims | any(.key == $k) | not) or
       (reduce $dims[] as $d (1; . * ($d.value | length))) > 256 or ($include | length) > 256
    then null
    else
      def fits($entry): . as $c |
        all($entry | to_entries[]; . as $e |
          ([$c[] | select(.key == $e.key)] | first) as $v |
          $v == null or ($e.value | same_value($v.value)));
      (if ($dims | length) == 0 then []
       else reduce $dims[] as $d ([[]]; [.[] as $c | $d.value[] as $v | $c + [{key: $d.key, value: $v}]])
       end | map(select(. as $c | any($exclude[]; . as $x | $c | fits($x)) | not))) as $cross |
      ([$cross[] | . as $c |
        {named: $c,
         extra: (reduce ($include[] | select(. as $x | $c | fits($x))) as $x ({}; . + $x) | to_entries |
                 map(select(.key as $k | $c | any(.key == $k) | not)))}] +
       [$include[] | . as $x | select(any($cross[]; fits($x)) | not) | to_entries |
        # GitHub puts the keys of the lists first.
        {named: (map(select(.key as $k | $dims | any(.key == $k))) +
                 map(select(.key as $k | $dims | any(.key == $k) | not))), extra: []}]) |
      if length == 0 then null
      else map(map_values(map(.value |= if . == null then "" else matrix_value end))) end
    end
  end;

# matrix.<key> and matrix['<key>'] in a text, replaced by the values of one
# combination.  An unset key becomes $unset, or stays when that is null.
def subst_matrix($combo; $unset):
  ($combo.named + $combo.extra | map({key: (.key | ascii_downcase), value}) | from_entries) as $values |
  gsub("(?<all>\\$\\{\\{\\s*matrix(\\.(?<a>[A-Za-z_][A-Za-z0-9_-]*)|\\[\\s*'(?<b>[^']*)'\\s*\\])\\s*\\}\\})";
    $values[.a // .b | ascii_downcase] // $unset // .all);

# Texts of a workflow that are evaluated as expressions: every ${{ }}, and the
# "if" of a job or a step.  Any other key called "if" is an input, a variable or
# a matrix key.
def expressions:
  [.. | strings | scan(expr_re)] +
  [.jobs[] | objects | .["if"], (.steps | arrays | .[] | objects | .["if"]) | strings];

# Every use of the secrets context, as {name}; the name is null when it is not in
# the file, such as secrets[matrix.name] or toJSON(secrets).  Spaces and quoted
# text are taken out from left to right, so neither a text with this word nor a
# job, step or output called "secrets" counts.
def secret_uses:
  [expressions[] |
   gsub("(?<text>'[^']*')|\\s+"; .text // "") |
   match("'[^']*'|(?<![a-z0-9_.-])(?<use>secrets)(?![a-z0-9_-])(?:\\.(?<a>[a-z_][a-z0-9_-]*)|\\['(?<b>[^']+)'\\]|\\[\"(?<c>[^\"]+)\"\\])?"; "gi") |
   [.captures[] | {key: .name, value: .string}] | from_entries |
   select(.use != null) | {name: (.a // .b // .c)}];

def extract_secrets: [secret_uses[].name | values] | unique;

def has_computed_secret: secret_uses | any(.name == null);

# ---- Process a single workflow into a model ---------------------------------
def trigger_names:
  if type == "string" then [.]
  elif type == "array" then map(tostring)
  elif type == "object" then keys
  else [] end;

# ---- Whether a workflow runs for a pull request to a branch ------------------
# Every def here answers "yes", "no" or "maybe".  Only a form that is proven may
# give "yes" or "no".
#   pull_request, pull_request_target   the branch filter and the types decide
#   pull_request_review                 yes, it has no branch filter
#   push                                it runs for the branch the changes come
#       from: yes when it runs for every branch, no when it runs only for the
#       target branch itself, else maybe.  A tag can be on the last commit of the
#       pull request, so a push for tags is maybe
#   merge_group, deployment, deployment_status   maybe: the file does not show
#       whether there is a merge queue or a deployment
#   events that GitHub does not evaluate for a pull request   no
# A path filter changes nothing: a required check that it leaves out stays
# pending, so the pull request waits for it.

def other_events: [
  "branch_protection_rule", "check_run", "check_suite", "create", "delete",
  "discussion", "discussion_comment", "fork", "gollum", "issue_comment",
  "issues", "label", "milestone", "page_build", "public",
  "pull_request_review_comment", "registry_package", "release",
  "repository_dispatch", "schedule", "status", "watch", "workflow_dispatch",
  "workflow_run"];

def pull_request_types: [
  "assigned", "unassigned", "labeled", "unlabeled", "opened", "edited",
  "closed", "reopened", "synchronize", "converted_to_draft", "locked",
  "unlocked", "enqueued", "dequeued", "milestoned", "demilestoned",
  "ready_for_review", "review_requested", "review_request_removed",
  "auto_merge_enabled", "auto_merge_disabled"];

def one_of($list): . as $x | $list | any(. == $x);

# All parts have to hold.
def every($parts):
  if any($parts[]; . == "no") then "no" elif any($parts[]; . == "maybe") then "maybe" else "yes" end;

# The texts of a filter, or null when it is empty or holds anything else.
def filter_list:
  (if type == "array" then . elif type == "string" then [.] else [] end) |
  if length > 0 and all(.[]; type == "string") then . else null end;

# Whether the branch pattern in . (without "!") fits $branch.  Read exactly, as
# GitHub documents them: "*" without a slash, "**", a list such as [0-9a-f], and
# ? or + after a character or a list.  Any other form, such as "**/", is only
# compared up to its first special character.
def pattern_fits($branch):
  if test("^([^*?+\\[\\]\\\\!][?+]?|\\[([A-Za-z0-9](-[A-Za-z0-9])?)+\\][?+]?|\\*(?![*?+])|\\*\\*(?![*/?+]))+$") then
    (gsub("\\*\\*"; "\u0001") | gsub("(?<c>[.^$|(){}])"; "\\" + .c) |
     gsub("\\*"; "[^/]*") | gsub("\u0001"; ".*")) as $re |
    (try ($branch | test("^" + $re + "$")) catch null) |
    if . == null then "maybe" elif . then "yes" else "no" end
  else
    capture("^(?<p>[^?+\\[\\]\\\\!*]*)(?<c>.?)") |
    # ? and + belong to the character before them.
    (if .c == "?" or .c == "+" then .p[:-1] else .p end) as $start |
    if $branch | startswith($start) then "maybe" else "no" end
  end;

# The branches and branches-ignore filters of an event in ., for $branch.
def branch_filter($branch):
  if has("branches") and has("branches-ignore") then "maybe"
  elif has("branches") then
    (.branches | filter_list) as $list |
    if $list == null or all($list[]; startswith("!")) then "maybe"
    else
      # A later pattern overrules an earlier one.
      reduce $list[] as $p ("no";
        ($p | startswith("!")) as $not |
        ($p | if $not then .[1:] else . end | pattern_fits($branch)) as $fit |
        (if $not then "no" else "yes" end) as $to |
        if $fit == "yes" then $to elif $fit == "maybe" and . != $to then "maybe" else . end)
    end
  elif has("branches-ignore") then
    (.["branches-ignore"] | filter_list) as $list |
    if $list == null or any($list[]; startswith("!")) then "maybe"
    else [$list[] | pattern_fits($branch)] |
      if any(.[]; . == "yes") then "no" elif any(.[]; . == "maybe") then "maybe" else "yes" end
    end
  else "yes" end;

def type_filter:
  if has("types") | not then "yes"
  else
    (.types | filter_list) as $list |
    if $list == null or any($list[]; one_of(pull_request_types) | not) then "maybe"
    elif all($list[]; . == "closed") then "no"
    else "yes" end
  end;

# Whether a push runs for the branch a pull request comes from, which can be
# any branch but $branch.
def push_filter($branch):
  if has("branches") and has("branches-ignore") then "maybe"
  elif has("branches") then
    (.branches | filter_list) as $list |
    if $list == null then "maybe"
    elif all($list[]; . == $branch and (test("[*?+\\[\\]\\\\!]") | not)) then
      if has("tags") or has("tags-ignore") then "maybe" else "no" end
    elif ($list | rindex(["**"])) as $all |
         $all != null and all($list[$all + 1:][]; test("^![^*?+\\[\\]\\\\!]")) then "yes"
    else "maybe" end
  elif has("branches-ignore") then
    (.["branches-ignore"] | filter_list) as $list |
    if $list != null and all($list[]; test("^[^*?+\\[\\]\\\\!]")) then "yes" else "maybe" end
  elif has("tags") or has("tags-ignore") then "maybe"
  else "yes" end;

# One event with its settings $set.  A path filter is not looked at: a required
# check that it leaves out stays pending, so the merge waits for it all the same.
def event_runs($event; $set; $branch):
  ($set // {}) as $c |
  def only($allowed): ($c | type) == "object" and all($c | keys[]; one_of($allowed));
  if $event | one_of(other_events) then "no"
  elif $event == "pull_request" or $event == "pull_request_target" then
    if only(["branches", "branches-ignore", "paths", "paths-ignore", "types"]) then
      every([$c | branch_filter($branch), type_filter])
    else "maybe" end
  elif $event == "pull_request_review" and only(["types"]) then "yes"
  elif $event == "push" and
       only(["branches", "branches-ignore", "tags", "tags-ignore", "paths", "paths-ignore"]) then
    $c | push_filter($branch)
  else "maybe" end;

# The value of "on" in ., for one branch.  A workflow_call runs when its caller
# runs, so it is left to the callers.
def runs_for($branch):
  (if type == "string" then [[., null]]
   elif type == "array" then map([tostring, null])
   elif type == "object" then to_entries | map([.key, .value])
   else [] end) as $events |
  if $events == [] then "maybe"
  else
    [$events[] | select(.[0] != "workflow_call") | event_runs(.[0]; .[1]; $branch)] |
    if any(.[]; . == "yes") then "yes" elif any(.[]; . == "maybe") then "maybe" else "no" end
  end;

# ---- The names a job can report ----------------------------------------------
# A name is {n, k, w}.  k says how certain it is:
#   sure  the job reports exactly this name when it runs
#   skip  it may report this name instead when it is skipped
#   open  n is a pattern, and w says why the name is not certain
# A status other than "unknown" needs every name of the job, so one open name
# makes it "unknown".  Only forms that are proven may be sure; a form that is
# not listed below has to come out as open.
# with_names adds r: for every branch, whether the workflow that starts the job
# runs for a pull request (runs), and whether a rule requires it (ruled).
def sure_name: {n: ., k: "sure"};
def open_name($why): {n: ., k: "open", w: $why};

def why_run: "check names unknown until run";
def why_form: "check names not certain from the file";
def why_long: "long name, GitHub may shorten it";
def why_inner: "inner names unknown";
def why_caller: "another caller is possible";

# A name after its matrix values are filled in.  Sure are plain texts of at most
# 100 characters.  The space at the end of a calling job's name is dropped, as
# seen in real runs; for other jobs that is not proven.
def own_names($caller):
  . as $text | trim as $n |
  if has_expr then [to_pattern | open_name(why_run)]
  elif $n == "" or ($n | test("[\u0000-\u001f]")) then ["\u0001" | open_name(why_form)]
  elif ($n | if is_ascii then length else length * 2 end) > 100 then
    [($n, $n[0:90] + "\u0002") | open_name(why_long)]
  elif $n != $text and (($caller | not) or ($text | startswith($n) | not)) then
    [$n | open_name(why_form)]
  else [$n | sure_name] end;

# The checks of one job: {label, runner, own, skip}.  own holds the names of the
# job itself, skip those of the same job when it is skipped: the name without
# the values, or with its expressions as they are written.
def job_checks($name; $runner; $matrix; $combos; $caller):
  ([$name, ($name | gsub(expr_re; ""))] | unique | map({n: trim, k: "skip"} | select(.n != ""))) as $skip |
  (if $matrix == null then
     [{label: $name, runner: $runner, own: ($name | own_names($caller)),
       skip: (if $name | has_expr then $skip else [] end)}]
   elif $combos != null then
     [$combos[] as $combo |
      ([$combo.named[].value | select(. != "")] | join(", ")) as $values |
      (if ($name | has_expr) then ($name | subst_matrix($combo; ""))
       elif $values == "" then $name
       else $name + " (" + $values + ")" end) as $n |
      {label: $n, runner: ($runner | subst_matrix($combo; null)), own: ($n | own_names($caller)), $skip}]
   else
     (if ($matrix | tostring | has_expr) or $matrix == "unreadable" then why_run else why_form end) as $why |
     [{label: $name, runner: $runner, $skip,
       own: [(if ($name | has_expr) then ($name | to_pattern)
              # Without any value to show, the name stays as it is.
              else ($name, $name + " (\u0002)", $name + " (\u0002") end) | open_name($why)]}]
   end);

def process_workflow($rcs):
  if .error then
    { file, rel, name: .file,
      triggers: ("unknown (" + .error + ")"),
      jobs: [], secrets: [], error: .error }
  elif .data == null or (.data | type) != "object" or (.data.jobs | type) != "object" then
    { file, rel,
      name: (if .data and (.data | type) == "object" then (.data.name // .file | tostring)
             else .file end),
      triggers: "unknown",
      jobs: [], secrets: [], error: "not a workflow" }
  else
    .data as $d | .raw as $raw | .file as $file | .rel as $rel |
    ($d.name // $file | tostring) as $wf_name |
    ($d.on | trigger_names) as $on |

    [($d.jobs // {}) | to_entries[] |
     .key as $jid | .value as $job | ($job | if type == "object" then . else {} end) as $j |
     (.key as $id | (try $raw.jobs[$id] catch null) // {}) as $r |
     ($j.name // "" | matrix_value | if . == "" then $jid else . end) as $jname |
     ($j."runs-on" // "unknown" | tostring) as $runner |
     ($j.uses != null) as $reusable |
     ($j.strategy | if type == "object" then .matrix
                    elif . == null then null
                    else "unreadable" end) as $matrix |
     { id: $jid, name: $jname, uses: $j.uses, reusable: $reusable,
       timeout: ($j."timeout-minutes" // "unknown" | tostring),
       environment: ($j.environment | env_name),
       secrets_inherit: ($j.secrets == "inherit"),
       checks: (job_checks($jname; $runner; $matrix;
                           (if $matrix == null then null
                            else $matrix | fixed_combinations(try $r.strategy.matrix catch null) end); $reusable) |
                # A name that is a number or a boolean, or no job at all.
                if ($job | type) == "object" and ($j.name | . == null or type == "string") and
                   ($j.strategy | . == null or type == "object") and
                   ($j.strategy | . == null or (has("matrix") | not) or .matrix != null) then .
                else map(.own |= map(.k = "open" | .w //= why_form)) end) }
    ] as $jobs |
    { file: $file, rel: $rel, name: $wf_name,
      triggers: ($d.on | trigger_desc),
      called: ($on | any(. == "workflow_call")),
      r: [$rcs[] | {runs: (.branch as $b | $d.on | runs_for($b)),
                    ruled: (.workflows | any(.path == $rel))}],
      direct: ($on == [] or ($on | any(. != "workflow_call"))),
      jobs: $jobs, secrets: ($d | extract_secrets),
      secrets_computed: ($d | has_computed_secret) }
  end;

# ---- Workflows that other workflows call ------------------------------------

# "<a> / <b>" for every name of the calling jobs $a and the called jobs $b.  $a
# has no skipped names: a skipped calling job does not start its workflow.
def join_names($a; $b):
  [$a[] as $x | $b[] as $y |
   {n: ($x.n + " / " + $y.n), k: (if $x.k == "open" or $y.k == "open" then "open" else $y.k end),
    w: ($x.w // $y.w), r: $x.r}];

# A caller that is not known may run at any time.
def unknown_caller($wfs):
  "\u0002" | open_name(why_caller) | .r = [$wfs[0].r[]? | {runs: "maybe", ruled: false}];

# The names a job of a called workflow gets in front, from every job in this
# repository that calls workflow $rel.  A caller in a called workflow has its
# own callers in front.  Longer chains than $depth are open.
def caller_names($wfs; $rel; $depth):
  [$wfs[] as $w | $w.jobs[] | select(.uses == "./" + $rel) | .checks[].own as $own |
   (if $w.direct then $own[] | .r = $w.r else empty end),
   (if $w.called then
      join_names((if $depth > 0 then caller_names($wfs; $w.rel; $depth - 1)
                  else [unknown_caller($wfs)] end); $own)[]
    else empty end)
  ] | unique;

# Every name one check of a job can report inside its own workflow.  A job that
# calls a workflow reports one check for each job of that workflow ($in), or
# only its own name when it is skipped.
def called_names($in):
  .skip + (if $in == null then .own
           else (.own | map(select(.k == "sure") | .k = "skip")) + join_names(.own; $in) end);

# The names of the jobs in the workflow that a job calls.  They are open when
# the file was not read, cannot be called, is called in another form than
# ./<file>, or when the chain of calls is longer than $depth.
def inner_names($wfs; $uses; $depth):
  ([$wfs[] | select(.error == null and .called and "./" + .rel == $uses)] | first) as $w |
  if $w == null or $depth == 0 then ["\u0002" | open_name(why_inner)]
  else
    [$w.jobs[] | (if .reusable then inner_names($wfs; .uses; $depth - 1) else null end) as $in |
     .checks[] | called_names($in)[]] | unique
  end;

# In a workflow started by workflow_call, a job reports as "<caller> / <job>".
# Then settle for each check:
#   names  every name it can report that is a plain text
#   open   patterns of the names that are not certain, each with its reason w
#   why    the reason of the first of them; null when names is complete
# $unseen: a caller may exist that caller_names does not find.
def with_names($wfs; $unseen):
  . as $w |
  (if .called then
     caller_names($wfs; .rel; 4) + (if $unseen then [unknown_caller($wfs)] else [] end)
   else [] end) as $callers |
  .jobs |= map(. as $job |
    (if .reusable then inner_names($wfs; .uses; 4) else null end) as $in |
    .checks |= map(
      called_names($in) as $all |
      ((if $w.direct then $all | map(.r = $w.r) else [] end) + join_names($callers; $all)) as $forms |
      ([.own[].w | values] | first) as $why_own |
      ([$forms[].w | values] | first) as $why |
      .names = ([$forms[] | select(.k != "open") | {n, k, r}] | unique) |
      .open = ([$forms[] | select(.k == "open") | {n, w, r}] | unique) |
      .why = $why |
      .suffix = ((if $in != null and all($in[]; .w == why_inner) then " (inner names unknown)"
                  elif $in != null then " (reports the jobs of " + ($job.uses | esc) + ")"
                  else "" end) +
                 (if $why == null then ""
                  elif $why_own != null then " (" + $why_own + ")"
                  elif $in != null and all($in[]; .w == why_inner) then ""
                  elif $in != null and any($in[]; .w != null) then
                    " (" + ([$in[].w | values] | first) + ")"
                  elif $why == why_caller then " (" + $why + ")"
                  else " (calling job: " + $why + ")" end) +
                 (if $w.direct then "" else " (reported under the calling job)" end))));

# ---- Required-check classification -------------------------------------------

# Classify one check of a job against the required checks.
# $consumed: a list with, for each branch, an object with the required names that
# some job reports exactly for a pull request to that branch.
# Returns {status, possible}: possible holds, for each branch, the required names
# that this check may account for without being certain.
# "blocking" is written only when a required name is exactly a name the job
# reports in a workflow that runs for a pull request to the branch.
# "non-blocking" is written only when no name the job can report there is
# required and all of them are known; a workflow that never runs for a pull
# request reports none.  Everything else is unknown.  A required name that may
# belong to the job is named in the status.
def classify($check; $rcs; $consumed):
  if ($rcs | length) == 0 then {status: "unknown", possible: []}
  else
    reduce range($rcs | length) as $i (
      { result: [], unknown_branches: [], hints: {}, possible: [] };

      $rcs[$i] as $rc |
      # What the job can report for a pull request to this branch.
      [$check.names[] | select(.r[$i].runs != "no")] as $names |
      [$check.open[] | select(.r[$i].runs != "no")] as $open |
      ([$open[].w] | first) as $why |
      any(($check.names + $check.open)[]; .r[$i].ruled) as $ruled |

      if $rc.state == "none" and ($ruled | not) then
        .possible += [[]] | .result += ["non-blocking (" + $rc.branch + ")"]
      elif $rc.state == "unknown" then
        .possible += [[]] | .unknown_branches += [$rc.branch]
      else
        # Same name, or the same but for case, spaces or a skipped job.
        [$names[] as $c | ($rc.by_key[$c.n | key] // [])[] |
         {name: ., same: ($c.k == "sure" and trim == $c.n), runs: $c.r[$i].runs}] as $hits |
        ([$hits[] | select(.same and .runs == "yes") | .name] | unique) as $exact |
        ([$hits[].name] | unique - $exact) as $near |
        # The name is certain, only the trigger is not.
        [$hits[] | select(.same) | .name] as $same |
        # A pattern without any text of its own fits every name.
        [$rc.names[] | . as $n |
         select(any($open[].n | select(test("[^\u0001\u0002 /()]")); . as $p | $n | matches_pattern($p)))] as $fit |
        .possible += [$near + $fit] |
        if ($exact | length) > 0 then
          .result += ["blocking (" + $rc.branch + ")"]
        elif $why != null or ($near | length) > 0 or $ruled then
          .unknown_branches += [$rc.branch] |
          # A name that another job reports is worth a hint only when nothing
          # else in the row says why the status is unknown.
          [$rc.names[] | . as $n | select($near + $fit | any(. == $n)) |
           select($why == null or ($consumed[$i][$n] | not))] as $hint |
          if ($hint | length) > 0 then
            .hints[$rc.branch] = ", could be: " + $hint[0] +
              (if $same | any(. == $hint[0]) then ", depends on the trigger" else "" end) +
              (if ($hint | length) > 1 then ", and " + ($hint | length - 1 | tostring) + " more" else "" end)
          elif $ruled then
            .hints[$rc.branch] = ", a rule requires a workflow with this path"
          else . end
        else
          .result += ["non-blocking (" + $rc.branch + ")"]
        end
      end
    ) |
    # Name unknown branches specifically.
    (.unknown_branches | unique) as $ub | .hints as $hints |
    ([$ub[] | "unknown (" + . + ($hints[.] // "") + ")"]) as $unk |
    ([.result[] | select(startswith("blocking"))] | length > 0) as $has_blocking |
    ([.result[] | select(startswith("non-blocking"))] | length > 0) as $has_nonblocking |
    (if ($ub | length) > 0 then
       $unk | join(", ")
     else "" end) as $unk_str |

    (if $has_blocking then
       ([.result[] | select(startswith("blocking"))] | join(", ")) as $blk |
       (if ($ub | length) > 0 then $blk + ", " + $unk_str
        elif $has_nonblocking then .result | join(", ")
        else $blk end)
     elif ($ub | length) > 0 then
       if $has_nonblocking then
         (.result + $unk) | join(", ")
       else
         if ($ub | length) == ($rcs | length) and $hints == {} then "unknown"
         else $unk_str end
       end
     elif $has_nonblocking then
       if (.result | all(startswith("non-blocking"))) then "non-blocking"
       else .result | join(", ") end
     else "unknown" end) as $status |
    {status: $status, possible: .possible}
  end;

# ---- Rows of a workflow section ---------------------------------------------
# Returns {rows, possible}.
def job_data($wf; $rcs; $consumed):
  reduce ($wf.jobs[] | . as $job | .checks[] | {job: $job, check: .}) as $r (
    {rows: [], possible: [$rcs[] | []]};
    classify($r.check; $rcs; $consumed) as $c |
    .rows += ["| " + ($r.check.label | esc) + $r.check.suffix + " | " + ($r.job.id | esc) +
              " | " + ($c.status | esc) + " | " + ($r.check.runner | esc) + " | " +
              ($r.job.timeout | esc) + " |"] |
    .possible = [range($rcs | length) as $i | .possible[$i] + ($c.possible[$i] // [])]
  ) | .rows |= join("\n");

# ---- Stage-kind matching (whole words on name and id) -----------------------
def stage_jobs($wfs; $word):
  [$wfs[] | .jobs[] |
   select((.id | word_match($word)) or (.name | word_match($word))) | .checks[].label
  ] | unique | if length == 0 then ["unknown"] else . end |
  map(esc) | join(", ");

# Unmatched required checks -- names that no job reports for a pull request to
# the branch.  "no matching job" is certain only when every file was read and
# every name of every job is known, and no rule requires a whole workflow: it
# runs without its filters, or lies in another repository.  $consumed, $possible and $uncertain have an
# entry for each branch; $reported holds the names of all jobs.
def unmatched_checks($rcs; $consumed; $possible; $reported; $unread; $uncertain):
  [range($rcs | length) as $i | $rcs[$i] |
   .branch as $br | (.workflows | length > 0) as $ruled |
   (.names[] | . as $n |
    select($consumed[$i][$n] | not) |
    "| " + esc + " | " + ($br | esc) + " | " +
    (if $possible[$i][$n] or ($uncertain[$i] and ($unread | not)) then
       "unknown (a job whose check name is not certain may report it)"
     elif $unread then "unknown (a workflow file could not be read)"
     elif $ruled then "unknown (a workflow that a rule requires may report it)"
     elif $reported[trim] then
       "no matching job for a pull request (only in a workflow that does not run for one)"
     else "no matching job" end) + " |"),
   (.apps[] | "| " + esc + " | " + ($br | esc) + " | reported by another app, not by a workflow job |")
  ];

# ---- Promotion chain -------------------------------------------------------
def promo_section($pc):
  if ($pc | length) == 0 then
    "Promotion chain: unknown.\n- staging: unknown\n- production: unknown\n- rollback: unknown"
  else
    "Promotion chain:\n\n| ID | Branch |\n|----|--------|\n" +
    ([$pc[] |
      "| " + ((.id // .name // "unknown") | tostring | esc) +
      " | " + ((.branch // "unknown") | tostring | esc) + " |"
     ] | join("\n")) + "\n\n" +
    # Whole-word match on id or name for staging/production.
    ([$pc[] | select(
       ((.id // "") | tostring | test("^(staging|stage)$"; "i")) or
       ((.name // "") | tostring | test("^(staging|stage)$"; "i"))
     )] | if length > 0 then
       "- staging: " + (.[0].branch // "unknown" | tostring | esc) else
       "- staging: unknown" end) + "\n" +
    ([$pc[] | select(
       ((.id // "") | tostring | test("^(production|prod)$"; "i")) or
       ((.name // "") | tostring | test("^(production|prod)$"; "i"))
     )] | if length > 0 then
       "- production: " + (.[0].branch // "unknown" | tostring | esc) else
       "- production: unknown" end) + "\n" +
    "- rollback: unknown"
  end;

# ==== MAIN PIPELINE ==========================================================
[.required_checks[] |
 .by_key = (reduce .names[] as $n ({}; .[$n | key] += [$n]))] as $rcs |
.promo_chain as $pc |
([.workflows[] | select(.unread == null) | .rel | esc]) as $files_read |
([.workflows[] | select(.unread != null) | (.rel | esc) + " (" + .unread + ")"] +
 [.folders[] | esc + " (a folder)"]) as $files_not_read |

[.workflows[] | process_workflow($rcs)] as $read |
# Every caller is known when every file was read and every job that calls a
# workflow calls one that was read, in the form ./<file>.
($read | any(.error != null)) as $unread |
([$read[] | select(.error == null and .called) | "./" + .rel]) as $callable |
($unread or any($read[].jobs[] | select(.reusable) | .uses; . as $u | $callable | any(. == $u) | not)) as $unseen |
[$read[] | if .error then . else with_names($read; $unseen) end] as $wfs |
[range($rcs | length) as $i |
 any($wfs[].jobs[].checks[].open[]; .r[$i].runs != "no")] as $uncertain |

# Required names that some job reports exactly: in any run, and for each branch
# in the runs for a pull request.
[$wfs[].jobs[].checks[].names[] | select(.k == "sure")] as $sure |
(reduce $sure[] as $c ({}; .[$c.n] = true)) as $reported |
[range($rcs | length) as $i |
 (reduce ($sure[] | select(.r[$i].runs == "yes")) as $c ({}; .[$c.n] = true)) as $here |
 reduce ($rcs[$i].names[] | select($here[trim])) as $n ({}; .[$n] = true)] as $consumed |

# Pipeline summary table.
([$wfs[] |
  "| " + (.name | esc) + " | " + (.rel | esc) + " | " + (.triggers | esc) +
  " | " + (.jobs | length | tostring) + " |"
 ] | join("\n")) as $pipeline_summary |

# Per-workflow sections, and the names that an uncertain job may report.
(reduce ($wfs[]) as $wf ({sections: [], possible: [$rcs[] | {}]};
  if $wf.error then
    .sections += ["\n### " + ($wf.name | esc) + " (" + ($wf.rel | esc) +
                  ")\n\nunknown (" + $wf.error + ")\n"]
  else
    job_data($wf; $rcs; $consumed) as $jd |
    .sections += ["\n### " + ($wf.name | esc) + " (" + ($wf.rel | esc) +
                  ")\n\n| Check Name | Job ID | Status | Runner | Timeout |\n" +
                  "|------------|--------|--------|--------|--------|\n" +
                  $jd.rows + "\n"] |
    .possible = [range($rcs | length) as $i |
      reduce $jd.possible[$i][] as $n (.possible[$i]; .[$n] = true)]
  end
)) as $wf_result |
($wf_result.sections | join("\n")) as $wf_sections |

unmatched_checks($rcs; $consumed; $wf_result.possible; $reported; $unread; $uncertain) as $unmatched |
(if ($unmatched | length) > 0 then
  "\n### Required checks with no matching job\n\n" +
  "| Required Check | Branch | Status |\n" +
  "|----------------|--------|--------|\n" +
  ($unmatched | join("\n")) + "\n"
 else "" end) as $unmatched_section |

# Whole workflows that a rule requires.
([$rcs[] | .branch as $br | .workflows[] |
  "| " + (.label | esc) + " | " + ($br | esc) + " |"]) as $ruled |
(if ($ruled | length) > 0 then
  "\n### Required workflows\n\n" +
  "A rule requires these workflows as a whole. They must pass, but their jobs are not required checks.\n\n" +
  "| Workflow | Branch |\n|----------|--------|\n" + ($ruled | join("\n")) + "\n"
 else "" end) as $ruled_section |

# Quality gates.
stage_jobs($wfs; "build") as $build_jobs |
stage_jobs($wfs; "lint") as $lint_jobs |
stage_jobs($wfs; "test") as $test_jobs |
stage_jobs($wfs; "coverage") as $cov_jobs |

# Secrets.
([$wfs[] | . as $wf |
  (.secrets[] | "| " + (. | esc) + " | " + ($wf.rel | esc) + " |"),
  (if (.jobs | any(.secrets_inherit)) then
     "| (unknown) | " + ($wf.rel | esc) + " (inherited) |"
   else empty end),
  (if .secrets_computed then
     "| (unknown) | " + ($wf.rel | esc) + " (computed name) |"
   else empty end),
  (if .error then
     "| (unknown) | " + ($wf.rel | esc) + " (file could not be read) |"
   else empty end)
 ] | unique | join("\n")) as $secrets_rows |

# Deployment jobs.
([$wfs[] | . as $wf | .jobs[] |
  select(.environment != null and .environment != "unknown" and .environment != "null") |
  "| " + (.name | esc) + " | " + (.environment | esc) + " | " + ($wf.rel | esc) + " |"
 ] | join("\n")) as $deploy_rows |

# Required-checks summary.
(if ($rcs | length) > 0 then
  "Required checks supplied for " + ($rcs | length | tostring) + " branch(es): " +
  ([$rcs[] |
    ((.names | length) + (.apps | length)) as $n | (.workflows | length) as $w |
    (.branch | esc) + " (" +
    (if .state == "unknown" then "unknown"
     elif $n > 0 then ($n | tostring) + " required check" + (if $n != 1 then "s" else "" end)
     elif $w > 0 then "no required checks"
     else "none required" end) +
    (if $w > 0 then ", " + ($w | tostring) + " required workflow" + (if $w != 1 then "s" else "" end)
     else "" end) +
    ")"
  ] | join(", ")) + "."
 else "" end) as $rc_summary |

# Assemble the document.
"# CI Setup -- documentation-only audit\n\n" +
"## CI Platform\n\n" +
"GitHub Actions (documentation-only: read from existing workflows, not generated).\n\n" +
"## Pipeline\n\n" +
"| Workflow | File | Triggers | Jobs |\n" +
"|----------|------|----------|------|\n" +
$pipeline_summary + "\n" +
$wf_sections + "\n" +
$unmatched_section + $ruled_section + "\n" +
(if ($rc_summary | length) > 0 then $rc_summary + "\n\n" else "" end) +
"## Quality Gates\n\n" +
"Stage-kind coverage (jobs whose name or id contain the keyword as a whole word, singular or plural):\n\n" +
"| Stage | Matching Jobs | Threshold |\n" +
"|-------|---------------|----------|\n" +
"| build | " + $build_jobs + " | unknown |\n" +
"| lint | " + $lint_jobs + " | unknown |\n" +
"| test | " + $test_jobs + " | unknown |\n" +
"| coverage | " + $cov_jobs + " | unknown |\n\n" +
"## Secrets Management\n\n" +
"| Secret | Source |\n" +
"|--------|--------|\n" +
(if ($secrets_rows | length) > 0 then $secrets_rows + "\n" else "" end) +
"\nEnvironment separation: unknown.\n\n" +
"## Deployment Strategy\n\n" +
(if ($deploy_rows | length) > 0 then
  "Jobs with environment declarations:\n\n" +
  "| Job | Environment | Workflow |\n" +
  "|-----|-------------|----------|\n" +
  $deploy_rows + "\n\n"
 else "" end) +
promo_section($pc) + "\n\n" +
"## Monitoring and Notifications\n\n" +
"Monitoring: unknown.\nFailure alerts: unknown.\nStatus badge: unknown.\n\n" +
"## Pipeline Config\n\n" +
"Documentation-only mode -- no pipeline files were generated or modified.\n" +
"Workflow files read: " + (if $files_read == [] then "none" else $files_read | join(", ") end) + ".\n" +
(if $files_not_read == [] then ""
 else "Workflow files not read: " + ($files_not_read | join(", ")) + ".\n" end)
JQEOF

# What the text of required checks can hold.  A list that cannot be used is
# unknown: a name that is left out or misread would make a job non-blocking.
# _rc_text turns zero bytes into a control character, bash would drop them.
# jq turns bytes that are not UTF-8 into U+FFFD.
# shellcheck disable=SC2016
_JQ_RC_USABLE='
  def is_json: ltrimstr("\ufeff") | (try (fromjson | type) catch "") | . == "array" or . == "object";
  def text_lines: ltrimstr("\ufeff") | split("\n") | map(select(test("^\\s*$") | not));
  def usable_name: (test("^\\s*$") or test("[\u0000-\u001f\u007f\ufffd]")) | not;
  def usable_branch: . != "" and (test("[\\s\u0000-\u001f\u007f\ufffd]") | not);
'
_rc_text() { tr -d '\r' | tr '\000' '\001'; }

# ---------------------------------------------------------------------------
# _build_rc_json — build required-checks JSON array from parsed CLI args.
# Reads _RC_ENTRIES (array of branch=source strings) and _STDIN_CHECKS.
# Output: JSON array on stdout.
# ---------------------------------------------------------------------------
_build_rc_json() {
  local _json="[]"

  # _rc_add BRANCH STATE [NAMES_TEXT] — append one entry to _json.
  # NAMES_TEXT: newline-separated names (omit for empty).
  _rc_add() {
    local _b="$1" _s="$2" _nt="${3:-}"
    if [ -z "$_nt" ]; then
      _json="$(printf '%s' "$_json" | jq --arg b "$_b" --arg s "$_s" \
        '. += [{"branch":$b,"state":$s,"names":[]}]')"
    else
      _json="$(printf '%s' "$_nt" | jq -R -s --arg b "$_b" \
        'split("\n") | map(select(length>0)) |
         [{"branch":$b,"state":"known","names":.}]' |
        jq -s --argjson cur "$_json" '$cur + .[0]')"
    fi
  }

  # _rc_read_names BRANCH WHAT END — one name per line from stdin.  WHAT and END
  # are the start and the end of a warning.
  _rc_read_names() {
    local _read
    _read="$(_rc_text | jq -R -s -r "$_JQ_RC_USABLE"'
      if is_json then "\tbad" else text_lines |
      if . == [] then "\tempty" elif all(.[]; usable_name) then join("\n") else "\tbad" end end')"
    # A usable name holds no TAB.
    case "$_read" in
      $'\tempty') _warn "required-checks $2 is empty$3"; _rc_add "$1" "unknown" ;;
      $'\tbad')   _warn "required-checks $2 has a line that is not a check name$3"; _rc_add "$1" "unknown" ;;
      *)          _rc_add "$1" "known" "$_read" ;;
    esac
  }

  # Process --required-checks entries from the indexed array.
  local _i=0
  while [ "$_i" -lt "${_RC_ENTRY_COUNT:-0}" ]; do
    local _entry="${_RC_ENTRIES[$_i]}"
    _i=$((_i + 1))
    local _branch="${_entry%%=*}"
    local _source="${_entry#*=}"

    if [ "$_source" = "none" ]; then
      _rc_add "$_branch" "none"
    elif [ "$_source" = "unknown" ]; then
      _rc_add "$_branch" "unknown"
    elif [ "$_source" = "-" ]; then
      _rc_read_names "$_branch" "stdin for branch '$_branch'" ""
    elif [ ! -f "$_source" ] || [ ! -r "$_source" ]; then
      _warn "required-checks source for branch '$_branch' is missing or unreadable: $_source"
      _rc_add "$_branch" "unknown"
    else
      _rc_read_names "$_branch" "source for branch '$_branch'" ": $_source" < "$_source"
    fi
  done

  # Process --required-checks-stdin: group lines by branch.
  if [ "${_STDIN_CHECKS:-0}" -eq 1 ]; then
    local _stdin_raw
    _stdin_raw="$(_rc_text)"
    if [ -z "$(printf '%s' "$_stdin_raw" | grep -v '^[[:space:]]*$' || true)" ]; then
      _warn "required-checks-stdin: no usable input lines"
    else
      # Parse stdin into JSON, handling bad lines and empty names.
      local _stdin_json
      _stdin_json="$(printf '%s' "$_stdin_raw" | jq -R -s "$_JQ_RC_USABLE"'
        text_lines |
        # A line needs a TAB and a branch in front of it.
        map(select((contains("\t") and (split("\t")[0] | usable_branch)) | not)) as $bad_lines |
        (. - $bad_lines |
         map(split("\t") | {branch: .[0], name: (.[1:] | join("\t"))})
        ) as $parsed |
        ($parsed | map(select(.name | usable_name | not)) | [.[].branch] | unique) as $unusable_branches |
        ($parsed | map(select(.name | usable_name)) |
         # Order-preserving grouping (group_by sorts alphabetically).
         reduce .[] as $item ({order: [], map: {}};
           if .map[$item.branch] then
             .map[$item.branch].names += [$item.name]
           else
             .order += [$item.branch] |
             .map[$item.branch] = {branch: $item.branch, names: [$item.name]}
           end
         ) | [.order[] as $b | .map[$b]]
        ) as $grouped |
        # A branch with any unusable name becomes unknown, also when it
        # has no other line.
        # Collect all branch names in input order from $parsed.
        ($parsed | reduce .[] as $p ([];
          if any(. == $p.branch) then . else . + [$p.branch] end
        )) as $all_branches |
        ([$all_branches[] as $b |
          ($grouped | map(select(.branch == $b)) | first // null) as $g |
          if ($b | IN($unusable_branches[])) then
            {branch: $b, state: "unknown", names: []}
          elif $g then
            {branch: $b, state: "known", names: $g.names}
          else
            {branch: $b, state: "unknown", names: []}
          end
        ]) as $entries |
        {entries: $entries, bad_lines: $bad_lines,
         unusable_branches: $unusable_branches}
      ')"

      # A line without TAB or branch: refuse the entire input.
      local _bl
      _bl="$(printf '%s' "$_stdin_json" | jq -r '.bad_lines[]' 2>/dev/null || true)"
      if [ -n "$_bl" ]; then
        _die "required-checks-stdin: every non-blank line must be <branch><TAB><name>" 2
      fi

      local _unusable
      _unusable="$(printf '%s' "$_stdin_json" | jq -r '.unusable_branches | join(" ")' 2>/dev/null || true)"
      if [ -n "$_unusable" ]; then
        _warn "required-checks-stdin: an empty or unusable check name makes branch unknown: $_unusable"
      fi

      # Check for branch overlap with --required-checks.
      local _stdin_branches
      _stdin_branches="$(printf '%s' "$_stdin_json" | jq -r '.entries[].branch' 2>/dev/null || true)"
      if [ -n "$_stdin_branches" ]; then
        local _si=0
        while [ "$_si" -lt "$_RC_ENTRY_COUNT" ]; do
          local _rc_entry="${_RC_ENTRIES[$_si]}"
          local _rc_br="${_rc_entry%%=*}"
          if printf '%s\n' "$_stdin_branches" | grep -qxF "$_rc_br"; then
            _die "--required-checks and --required-checks-stdin both specify branch '$_rc_br'" 2
          fi
          _si=$((_si + 1))
        done
      fi

      _json="$(printf '%s' "$_stdin_json" | jq --argjson cur "$_json" \
        '$cur + .entries')"
    fi
  fi

  # Every branch gets the workflows that a rule requires and the checks of other
  # apps.  A branch without any answer about its checks is unknown.
  _json="$(printf '%s' "$_json" | jq 'map(. + {workflows: [], apps: []})')"
  _i=0
  while [ "$_i" -lt "${_RULE_ENTRY_COUNT:-0}" ]; do
    _json="$(printf '%s' "$_json" | jq --arg k "${_RULE_KINDS[$_i]}" --arg e "${_RULE_ENTRIES[$_i]}" '
      ($e | index("=")) as $at | $e[:$at] as $b | $e[$at + 1:] as $v |
      (if any(.[]; .branch == $b) then .
       else . + [{branch: $b, state: "unknown", names: [], workflows: [], apps: []}] end) |
      map(if .branch != $b then .
          elif $k == "app" then .apps += [$v]
          else ($v | capture("^(?<p>.*?)(@(?<id>[0-9]+))?$")) as $w |
            .workflows += [{path: $w.p,
              label: ($w.p + (if $w.id then " (repository " + $w.id + ")" else "" end))}] end)')"
    _i=$((_i + 1))
  done

  printf '%s' "$_json"
}

# ---------------------------------------------------------------------------
# _docs_only_generate — the docs-only code path using yq + jq.
# ---------------------------------------------------------------------------
_docs_only_generate() {
  _check_yq
  _check_jq

  # Provider check
  if [ -n "${PROVIDER:-}" ] && [ "${PROVIDER:-}" != "github-actions" ]; then
    _die "--docs-only supports only github-actions (got: $PROVIDER)" 1
  fi

  # Build required-checks JSON BEFORE any filesystem operations so that
  # validation failures (bad stdin, branch overlap) leave nothing behind.
  local _rc_json
  _rc_json="$(_build_rc_json)"

  local _repo_root="${REPO_ROOT:-$PROJECT_ROOT}"
  local _wf_dir="$_repo_root/.github/workflows"
  if [ ! -d "$_wf_dir" ]; then
    _die "no .github/workflows directory found at $_repo_root" 1
  fi

  # The document must be a plain file, or not there yet, and its folder must not
  # lead into the CI files.  A folder that is not there yet is made below the
  # nearest one that is.
  local _art_dir="$PROJECT_ROOT/.gaia/artifacts/test-artifacts"
  local _art="$_art_dir/ci-setup.md"
  if [ -L "$_art" ] || { [ -e "$_art" ] && [ ! -f "$_art" ]; }; then
    _die "$_art is not a regular file; move it away first" 1
  fi
  local _near="$_art_dir" _real _ci
  while [ ! -d "$_near" ]; do _near="$(dirname "$_near")"; done
  _real="$(CDPATH="" cd "$_near" && pwd -P)"
  for _ci in "$_repo_root/.github" "$PROJECT_ROOT/.github" \
             "$_repo_root/.gaia/ci-scripts" "$PROJECT_ROOT/.gaia/ci-scripts"; do
    [ -d "$_ci" ] || continue
    case "$_real/" in
      "$(CDPATH="" cd "$_ci" && pwd -P)"/*) _die "$_art_dir leads into the CI files ($_real)" 1 ;;
    esac
  done

  # Collect the workflow files into arrays before creating any directories.
  # A folder is no workflow file; it is only named.
  if [ ! -r "$_wf_dir" ] || [ ! -x "$_wf_dir" ]; then
    _die "$_wf_dir cannot be read" 1
  fi
  # shellcheck source=../../../scripts/lib/workflow-files.sh disable=SC1091
  . "$_ENGINE_SCRIPTS_DIR/lib/workflow-files.sh"
  local _wf_files=() _wf_kinds=() _wf_count=0 _folders="[]" _folder_names=""
  local _kind _pf
  while IFS= read -r -d '' _kind && IFS= read -r -d '' _pf; do
    if [ "$_kind" = "folder" ]; then
      _folder_names="$_folder_names; ${_pf##*/} ($(gaia_workflow_kind_text folder))"
      _folders="$(printf '%s' "$_folders" | jq -c --arg r ".github/workflows/${_pf##*/}" '. + [$r]')"
      continue
    fi
    _wf_files[_wf_count]="$_pf"
    _wf_kinds[_wf_count]="$_kind"
    _wf_count=$((_wf_count + 1))
  done < <(gaia_workflow_files "$_wf_dir")
  if [ "$_wf_count" -eq 0 ]; then
    _die "no workflow files found in $_wf_dir$_folder_names" 1
  fi

  # Artifact folder and temp files (created only after all pre-checks).
  mkdir -p "$_art_dir"
  _DOCS_TMP=""
  _DOCS_JSONL=""
  _DOCS_JSONL="$(mktemp)"
  _DOCS_TMP="$(mktemp "$_art_dir/ci-setup.md.XXXXXX")"
  trap 'rm -f "${_DOCS_TMP:-}" "${_DOCS_JSONL:-}" 2>/dev/null' EXIT
  trap 'rm -f "${_DOCS_TMP:-}" "${_DOCS_JSONL:-}" 2>/dev/null; trap - INT;  kill -INT  $$' INT
  trap 'rm -f "${_DOCS_TMP:-}" "${_DOCS_JSONL:-}" 2>/dev/null; trap - TERM; kill -TERM $$' TERM
  trap 'rm -f "${_DOCS_TMP:-}" "${_DOCS_JSONL:-}" 2>/dev/null; trap - HUP;  kill -HUP  $$' HUP

  # Convert each workflow to JSON (single walk).
  local _f _n=0
  for _f in "${_wf_files[@]}"; do
    local _wf_base _wf_rel _why
    _wf_base="${_f##*/}"
    _wf_rel=".github/workflows/$_wf_base"
    _why="$(gaia_workflow_kind_text "${_wf_kinds[$_n]}")"
    _n=$((_n + 1))
    if [ -n "$_why" ]; then
      jq -c -n --arg f "$_wf_base" --arg r "$_wf_rel" --arg w "$_why" \
        '{file:$f,rel:$r,data:null,error:("not read: " + $w),unread:$w}' >> "$_DOCS_JSONL"
      continue
    fi
    # Read twice: once as it is, once with every number as the text in the file.
    local _d _raw _line=""
    if _d="$(yq -o=json '.' "$_f" 2>/dev/null)" &&
       _raw="$(yq -o=json '(.. | select(tag == "!!int" or tag == "!!float")) tag = "!!str"' "$_f" 2>/dev/null)"; then
      # A file with more than one document is not a workflow.
      _line="$(printf '%s\n' "$_d" "$_raw" | jq -c -s --arg f "$_wf_base" --arg r "$_wf_rel" \
        'if length == 2 then {file:$f,rel:$r,data:.[0],raw:.[1]} else empty end' 2>/dev/null || true)"
    fi
    if [ -n "$_line" ]; then
      printf '%s\n' "$_line" >> "$_DOCS_JSONL"
    else
      jq -c -n --arg f "$_wf_base" --arg r "$_wf_rel" \
        '{file:$f,rel:$r,data:null,error:"parse error",unread:"parse error"}' >> "$_DOCS_JSONL"
    fi
  done

  # Build promotion-chain JSON from config
  local _pc_json="[]"
  if [ -n "${CONFIG:-}" ] && [ -f "${CONFIG:-}" ]; then
    _pc_json="$(yq -o=json '.ci_cd.promotion_chain // []' "$CONFIG" 2>/dev/null || echo '[]')"
    if [ "$_pc_json" = "null" ]; then _pc_json="[]"; fi
  fi

  # Run the jq program
  jq -s --argjson rc "$_rc_json" --argjson pc "$_pc_json" --argjson fo "$_folders" \
    '{workflows:.,required_checks:$rc,promo_chain:$pc,folders:$fo}' \
    "$_DOCS_JSONL" | jq -r "$_JQ_DOCS_ONLY" > "$_DOCS_TMP"

  # Fix permissions to follow umask (mktemp creates 0600).
  # Compute umask-based mode: 666 minus umask.
  local _um
  _um="$(umask)"
  local _mode
  _mode="$(printf '%04o' "$((0666 & ~0$_um))")"
  chmod "$_mode" "$_DOCS_TMP"

  mv "$_DOCS_TMP" "$_art"
  rm -f "$_DOCS_JSONL" 2>/dev/null
  trap - EXIT INT TERM HUP
  _log "wrote $_art (documentation-only)"
}

# ---------------------------------------------------------------------------
# _parse_docs_only_args — the only parser for a call that names --docs-only.
#
# One rule for every option, in every order:
#   - the options in the first list below take a value, the others take none
#   - a value is never empty and never starts with "-"
#   - an option without its value, or one that is not listed, is refused
#   - --regenerate or --project-slice anywhere in the call is a conflict
# ---------------------------------------------------------------------------
_parse_docs_only_args() {
  PROVIDER=""
  STACK=""
  PROJECT_ROOT=""
  CONFIG=""
  REPO_ROOT=""
  DOCS_ONLY=0
  _RC_ENTRIES=()
  _RC_ENTRY_COUNT=0
  _RULE_KINDS=()
  _RULE_ENTRIES=()
  _RULE_ENTRY_COUNT=0
  _STDIN_CHECKS=0
  _STDIN_SOURCE=0

  # Conflicts come first, so that no other mistake in the call hides them.
  local _a
  for _a in "$@"; do
    case "$_a" in
      --regenerate|--regenerate=*)
        _die "--docs-only and --regenerate are mutually exclusive" 2 ;;
      --project-slice|--project-slice=*)
        _die "--docs-only and --project-slice are mutually exclusive" 2 ;;
    esac
  done

  while [ $# -gt 0 ]; do
    case "$1" in
      --provider|--stack|--project-root|--config|--repo-root|--required-checks|--required-workflow|--other-app-check)
        case "${2:-}" in
          ""|-*) _die "$1 requires a value" 2 ;;
        esac ;;
    esac
    case "$1" in
      --provider)     PROVIDER="$2"; shift 2 ;;
      --stack)        STACK="$2"; shift 2 ;;
      --project-root) PROJECT_ROOT="$2"; shift 2 ;;
      --config)       CONFIG="$2"; shift 2 ;;
      --repo-root)    REPO_ROOT="$2"; shift 2 ;;
      --docs-only)    DOCS_ONLY=1; shift ;;
      --required-checks)
        local _rcval="$2"
        # Validate format: must contain =
        case "$_rcval" in
          *=*) : ;;
          *) _die "--required-checks value must be <branch>=<source> (got: $_rcval)" 2 ;;
        esac
        local _rcbranch="${_rcval%%=*}"
        [ -n "$_rcbranch" ] || _die "--required-checks: branch name is empty" 2
        # Store in indexed array (bash 3.2 safe, no eval).
        _RC_ENTRIES[_RC_ENTRY_COUNT]="$_rcval"
        _RC_ENTRY_COUNT=$((_RC_ENTRY_COUNT + 1))
        case "$_rcval" in *=-) _STDIN_SOURCE=$((_STDIN_SOURCE + 1)) ;; esac
        shift 2 ;;
      --required-checks-stdin)
        _STDIN_CHECKS=1; shift ;;
      --required-workflow|--other-app-check)
        case "$2" in
          =*|*=) _die "$1 value must be <branch>=<value> (got: $2)" 2 ;;
          *=*) : ;;
          *) _die "$1 value must be <branch>=<value> (got: $2)" 2 ;;
        esac
        _RULE_KINDS[_RULE_ENTRY_COUNT]=workflow
        [ "$1" = "--required-workflow" ] || _RULE_KINDS[_RULE_ENTRY_COUNT]=app
        _RULE_ENTRIES[_RULE_ENTRY_COUNT]="$2"
        _RULE_ENTRY_COUNT=$((_RULE_ENTRY_COUNT + 1))
        shift 2 ;;
      -h|--help)
        cat <<EOF
$SCRIPT_NAME — deterministic CI workflow generator

Usage:
  $0 --docs-only --project-root <dir> [--repo-root <dir>]
        [--required-checks <branch>=<file|none|->]
        [--required-checks-stdin]
        [--required-workflow <branch>=<path>[@<repository id>]]
        [--other-app-check <branch>=<name>]

  $0 --provider <ci> --stack <stack> --project-root <dir>
  $0 --provider <ci> --config <config> --project-root <dir>

--docs-only: write only ci-setup.md from existing workflows.
EOF
        exit 0 ;;
      *) _die "unknown flag: $1" ;;
    esac
  done

  # Conflict checks before anything is read or written.
  if [ "$_STDIN_CHECKS" -eq 1 ] && [ "$_STDIN_SOURCE" -gt 0 ]; then
    _die "stdin can be read once; use --required-checks-stdin for multi-branch piping or --required-checks <branch>=- for a single branch, not both" 2
  fi
  if [ "$_STDIN_SOURCE" -gt 1 ]; then
    _die "stdin can be read once; only one --required-checks <branch>=- is allowed" 2
  fi

  # Duplicate-branch check: same branch given twice is refused.
  local _seen_branches="" _i=0
  while [ "$_i" -lt "$_RC_ENTRY_COUNT" ]; do
    local _e="${_RC_ENTRIES[$_i]}"
    local _br="${_e%%=*}"
    case " $_seen_branches " in
      *" $_br "*) _die "--required-checks: branch '$_br' given more than once" 2 ;;
    esac
    _seen_branches="$_seen_branches $_br"
    _i=$((_i + 1))
  done
}

# ---------------------------------------------------------------------------
# main — entry point
# ---------------------------------------------------------------------------
main() {
  _CALL_ARGS=("$@")
  if _names_docs_only "$@"; then
    _parse_docs_only_args "$@"
  else
    _parse_args "$@"
  fi

  [ -n "$PROJECT_ROOT" ] || _die "--project-root required"
  [ -d "$PROJECT_ROOT" ] || _die "project root does not exist: $PROJECT_ROOT"

  # Docs-only path
  if [ "${DOCS_ONLY:-0}" -eq 1 ]; then
    _docs_only_generate
    exit 0
  fi

  # Determine if this is a multi-stack project
  local stack_count=0
  if [ -n "$CONFIG" ] && [ -f "$CONFIG" ]; then
    stack_count="$(count_config_stacks "$CONFIG")"
  fi

  if [ "$stack_count" -gt 1 ]; then
    # Multi-stack path: generate selective-tests + release + engine scripts
    [ -n "$PROVIDER" ] || PROVIDER="github-actions"

    if [ "$PROVIDER" != "github-actions" ]; then
      _warn "provider '$PROVIDER' is not yet supported for multi-stack generation (supported: github-actions)"
      exit 1
    fi

    _log "multi-stack project detected ($stack_count stacks) — generating selective-tests + release workflows"
    _generate_selective_tests "$CONFIG" "$PROJECT_ROOT"
    _generate_release_workflow "$CONFIG" "$PROJECT_ROOT"
    _vendor_engine_scripts "$CONFIG" "$PROJECT_ROOT"
  else
    # Single-stack path: existing behavior (requires --stack)
    if [ -z "$STACK" ] && [ -n "$CONFIG" ] && [ -f "$CONFIG" ] && [ "$stack_count" -eq 1 ]; then
      # Auto-detect stack language from config
      STACK="$(awk '
      BEGIN { in_stacks = 0 }
      /^stacks:/ { in_stacks = 1; next }
      in_stacks && /^[a-zA-Z_]/ { exit }
      in_stacks && /language:/ {
        val = $0
        sub(/.*language:[[:space:]]*/, "", val)
        gsub(/^[[:space:]]+/, "", val)
        gsub(/[[:space:]]+$/, "", val)
        gsub(/^"/, "", val); gsub(/"$/, "", val)
        print val
        exit
      }
      ' "$CONFIG")"
    fi
    _generate_single_stack
  fi

  exit 0
}

# Main-guard: only invoke main when executed directly (not when sourced).
# Sourcing must expose public functions without side-effects.
if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
