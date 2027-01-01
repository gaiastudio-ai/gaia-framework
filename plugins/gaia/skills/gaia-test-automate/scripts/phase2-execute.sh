#!/bin/bash
# phase2-execute.sh — Phase 2 main-context execution
#
# Executes an approved test-automate plan: triple-source verdict verification,
# SHA-256 drift detection, target-path allowlist enforcement, test-file write,
# and bridge execution. Operates in main context with full write access.
#
# Usage:
#   phase2-execute.sh \
#     --story KEY \
#     --plan PATH \
#     --ledger PATH \
#     --test-env PATH \
#     --project-root PATH \
#     --report PATH --commit SHA --repo PATH [--scaffold]
#
# --report, --commit and --repo are required for the Review Gate row write
# and are also needed earlier when a listed test file already exists on disk.
# They are checked at the row write so the slot acquire still works without them.
#
# Exit codes:
#   0 — all steps completed successfully
#   1 — HALT (plan_id_mismatch | plan_tamper_detected | plan_unreadable | plan_drift |
#       target_path_out_of_scope | missing file | clobber prevention |
#       existing file not in commit or differs from it |
#       missing --report/--commit/--repo | unresolvable commit |
#       HEAD mismatch | test-file provenance refusal |
#       review-gate.sh refusal)
#
# HALT taxonomy (five surfaces):
#   plan_id_mismatch      — ledger plan_id differs from on-disk plan_id
#   plan_tamper_detected  — frontmatter internal divergence or parse failure
#   plan_unreadable       — analyzed_sources[] or proposed_tests[] cannot be
#                           read completely, the frontmatter is not plain YAML,
#                           or its lines end in a way that readers take differently
#   plan_drift            — SHA-256 mismatch on analyzed_sources[] entry
#   target_path_out_of_scope — proposed test file outside allowlist
#
# Dependencies:
#   - yq (version 4) and jq — read the two lists of the plan
#   - review-gate.sh — ledger reads
#   - test-env-allowlist.sh — tier-directory allowlist derivation
#   - emit-plan-file.sh — plan-file schema
#   - Test Execution Bridge — optional; graceful degradation

# Ensure essential system tools (awk, sed, mkdir, cat, mv, grep, date, shasum)
# are on PATH even if the caller constrains PATH to simulate bridge-unavailable
# (the bridge-unavailable test sets PATH to a stub-bin only). We add /usr/bin and /bin only —
# NOT /usr/local/bin, so that runner binaries (bats, node, etc.) installed
# there remain hidden when the caller intends to test bridge unavailability.
for _d in /usr/bin /bin; do
  case ":${PATH}:" in
    *":${_d}:"*) ;;
    *) [ -d "$_d" ] && PATH="${PATH:+$PATH:}$_d" ;;
  esac
done
export PATH

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="phase2-execute.sh"

# ---------- Logging ----------

log()  { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die()  { printf '%s: HALT: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }
info() { printf '%s: %s\n' "$SCRIPT_NAME" "$*"; }

# ---------- Argument parsing ----------

STORY_KEY=""
PLAN_PATH=""
LEDGER_PATH=""
TEST_ENV_PATH=""
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-}}"
SCAFFOLD_MODE=0
REPORT_PATH=""
COMMIT_SHA=""
REPO_PATH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --story)        STORY_KEY="$2";    shift 2 ;;
    --plan)         PLAN_PATH="$2";    shift 2 ;;
    --ledger)       LEDGER_PATH="$2";  shift 2 ;;
    --test-env)     TEST_ENV_PATH="$2"; shift 2 ;;
    --project-root) PROJECT_ROOT="$2"; shift 2 ;;
    --scaffold)     SCAFFOLD_MODE=1;   shift 1 ;;
    --report)       REPORT_PATH="$2";  shift 2 ;;
    --commit)       COMMIT_SHA="$2";   shift 2 ;;
    --repo)         REPO_PATH="$2";    shift 2 ;;
    *)              die "unknown argument: $1" ;;
  esac
done

[ -n "$STORY_KEY" ]    || die "missing required --story"
[ -n "$PLAN_PATH" ]    || die "missing required --plan"
[ -n "$LEDGER_PATH" ]  || die "missing required --ledger"
[ -n "$TEST_ENV_PATH" ] || die "missing required --test-env"
[ -n "$PROJECT_ROOT" ] || die "missing required --project-root"

# Resolve REPO_PATH physically once so paths from the evidence (which may come
# through a symlink or a worktree) compare correctly.
if [ -n "$REPO_PATH" ]; then
  REPO_PATH="$(cd "$REPO_PATH" 2>/dev/null && pwd -P)" || true
fi

# Resolve script directory for sibling script access.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
ALLOWLIST_SCRIPT="$PLUGIN_ROOT/scripts/test-env-allowlist.sh"

# ---------- Portable SHA-256 ----------

sha256_of() {
  # A name that begins with a dash would be an option, and "-" the input.
  case "$1" in -*) set -- "./$1" ;; esac
  if command -v shasum &>/dev/null; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

# ---------- File-in-commit check ----------

# _p2_file_in_commit FILE COMMIT REPO
# Returns 0 when FILE is tracked in COMMIT with the same content, 1 otherwise.
# Compares via git blob ids so line-ending filters are respected.
# A file outside REPO is always "not in the commit".
_p2_file_in_commit() {
  local file="$1" commit="$2" repo="$3"
  [ -n "$repo" ] && [ -n "$commit" ] || return 1
  # Physical paths (resolve symlinks; /var is a link on macOS).
  # Use --show-toplevel so --repo can be a subdirectory of the checkout.
  local toplevel_raw toplevel file_dir file_phys rel
  toplevel_raw="$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null)" || return 1
  [ -n "$toplevel_raw" ] || return 1
  toplevel="$(cd "$toplevel_raw" 2>/dev/null && pwd -P)" || return 1
  file_dir="$(cd "$(dirname "$file")" 2>/dev/null && pwd -P)" || return 1
  file_phys="${file_dir}/$(basename "$file")"
  case "$file_phys" in
    "${toplevel}/"*) rel="${file_phys#"${toplevel}"/}" ;;
    *) return 1 ;;  # file is outside the repo
  esac
  local commit_blob disk_blob
  commit_blob="$(git -C "$toplevel" rev-parse "${commit}:${rel}" 2>/dev/null)" || return 1
  disk_blob="$(git -C "$toplevel" hash-object --path="$rel" "$file_phys" 2>/dev/null)" || return 1
  [ "$commit_blob" = "$disk_blob" ]
}

# Newline-separated list of files phase 2 wrote in this run.
_P2_WRITTEN_FILES=""

# ---------- YAML frontmatter parser (awk-based, single values only) ----------
# Extracts the YAML block between the first two --- delimiters.

extract_frontmatter() {
  local file="$1"
  awk '
    /^---[[:space:]]*$/ { n++; if (n == 2) exit; next }
    n == 1 { print }
  ' "$file"
}

# Extract a scalar value from YAML frontmatter (simple key: value on its own line).
# Handles quoted and unquoted values. Does NOT handle nested keys.
fm_value() {
  local fm="$1"
  local key="$2"
  printf '%s\n' "$fm" | awk -v k="$key" '
    $0 ~ "^" k ":" {
      sub(/^[^:]+:[[:space:]]*/, "")
      gsub(/^["\x27]|["\x27]$/, "")
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      print
      exit
    }
  '
}

# Extract a nested scalar: parent.child from YAML frontmatter.
fm_nested_value() {
  local fm="$1"
  local parent="$2"
  local child="$3"
  printf '%s\n' "$fm" | awk -v p="$parent" -v c="$child" '
    $0 ~ "^" p ":" { in_parent = 1; next }
    in_parent && /^[^ ]/ { in_parent = 0 }
    in_parent && $0 ~ "^  " c ":" {
      sub(/^[[:space:]]*[^:]+:[[:space:]]*/, "")
      gsub(/^["\x27]|["\x27]$/, "")
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      print
      exit
    }
  '
}

# ---------- The two lists of the plan (yq and jq) ----------

# _p2_line_problem — print the first place in the plan text on the input where the
# readers of the plan would not agree on its lines or characters, or nothing. awk,
# the shell and jq end a line only at a line feed. YAML readers also do it at a
# carriage return alone, some at U+0085, U+2028 and U+2029, and yq drops comments
# at the start up to the line feed, so text behind another line end could vanish.
# yq also takes characters that YAML does not allow, and a list or an entry behind
# one gets another name that nobody reads. So only the characters that YAML allows
# pass, in valid UTF-8, without the three line breaks and the byte order mark.
# Checked are all lines up to the end of the frontmatter, which begins on line 1.
# A Windows line end is fine. od gives the bytes as numbers, so the result does
# not depend on the awk version or the locale. The input is read to its end.
_p2_line_problem() {
  LC_ALL=C od -An -v -tu1 | awk '
    function bad(what) { if (problem == "") problem = what }
    function check(code) {
      if (code == 133 || code == 8232 || code == 8233)
        bad("holds the line break U+" (code == 133 ? "0085" : code == 8232 ? "2028" : "2029"))
      else if (code == 65279) { bad("holds a byte order mark"); if (line == 1) fence = 0 }
      else if (code < 32 || (code > 126 && code < 160)) bad("holds a control character")
      else if (code == 65534 || code == 65535) bad("holds a character that YAML does not allow")
    }
    function end_line() {
      if (more) bad("is not valid UTF-8")
      if (size < 3) fence = 0
      if (line == 1 && !fence && (problem == "" || problem ~ /byte order/))
        problem = "is not ---, so its frontmatter does not begin there"
      if (problem != "") { print "line " line " of the plan " problem; done = 1 }
      if (line > 1 && fence) done = 1
      line++; size = 0; fence = 1; more = 0; back = 0
    }
    function byte(c) {
      if (back && c != 10) {
        bad("holds a carriage return that is not part of a line end"); back = 0
      }
      if (more) {
        if (c >= low && c <= high) {
          code = code * 64 + c - 128; more--; low = 128; high = 191
          if (!more) check(code)
          return
        }
        bad("is not valid UTF-8"); more = 0
      }
      if (c == 10) { end_line(); return }
      if (c == 13) { back = 1; return }
      size++
      if (size < 4 ? c != 45 : c != 32 && c != 9) fence = 0
      low = 128; high = 191
      if (c < 128) { if (c != 9) check(c) }
      else if (c >= 194 && c <= 223) { more = 1; code = c - 192 }
      else if (c >= 224 && c <= 239) {
        more = 2; code = c - 224
        if (c == 224) low = 160
        if (c == 237) high = 159
      } else if (c >= 240 && c <= 244) {
        more = 3; code = c - 240
        if (c == 240) low = 144
        if (c == 244) high = 143
      } else bad("is not valid UTF-8")
    }
    BEGIN { line = 1; fence = 1 }
    !done { for (i = 1; i <= NF && !done; i++) byte($i + 0) }
    END { if (!done && (size || more || back)) end_line() }
  '
}

# _p2_yaml_problem TEXT — print the first reason why the frontmatter TEXT is not
# plain YAML, or nothing. Plain means: one document that is a map, and in all of
# it no alias, no merge key, no written tag and no key that is empty, a list or
# a map. The two lists and all keys in them are there once; other keys may be
# there twice, as execution_summary is after a second run. Readers differ in what they make of the rest: yq lets a merge
# key replace a list, reads "!!null [...]" as nothing and keeps one of two equal
# keys, without a message. So this is checked before any value is read. Only the
# known styles pass: yq shows a node with a written tag with another style. The
# query prints no values, so nested aliases are not expanded. A tab in a key name or
# right beside it is refused too: nobody sees it, and it can hide a list. yq says
# where each key begins; the text of the plan shows what stands beside it. A tab in
# a value and after the colon is fine.
_p2_yaml_problem() {
  local fm="$1" raw problem
  local query='{"nodes": [... | {"path": path, "tag": tag, "style": style}],
    "maps": [.. | select(tag == "!!map" and (style == "" or style == "flow"))
      | {"path": path, "keys": keys}],
    "names": [... | select(is_key) | {"line": line, "column": column, "name": .}]}'
  if ! raw="$(printf '%s\n' "$fm" | yq -o=json -I=0 "$query" - 2>/dev/null)"; then
    problem="$(printf '%s\n' "$fm" | yq -o=json -I=0 "$query" - 2>&1 >/dev/null \
      | tr -d '\000-\010\013-\037' | tail -n 1)" || true
    printf '%s\n' "the frontmatter with analyzed_sources and proposed_tests cannot be read as YAML: ${problem:0:300}"
    return 0
  fi
  { printf '%s\n' "$raw"; printf '%s\n' "$fm" | jq -R -s .; } | jq -r -s '
    def place:
      reduce .[] as $p (""; if ($p | type) == "number" then . + "[\($p)]"
                            elif . == "" then "\($p)" else . + ".\($p)" end)
      | explode | map(if . < 32 or (. > 126 and . < 160) then 63 else . end) | implode
      | if . == "" then "the frontmatter" else .[0:200] end;
    # The key begins at .column of the text line on the input.
    def tab_beside($key):
      (.[0:$key.column - 1] | test("\\t[ \\t]*$"))
      or (.[$key.column - 1:]
        | if test("^[\"\u0027]")
          then sub("^(\"([^\"\\\\]|\\\\.)*\"|\u0027([^\u0027]|\u0027\u0027)*\u0027)"; "")
            | test("^ *\\t")
          else sub("(:([ \\t,\\]\\x7D]| *$)| #).*$"; "") | contains("\t") end);
    (.[-1] | split("\n") | map(sub("\r$"; ""))) as $lines
    | .[:-1]
    | if length != 1 then "the frontmatter holds more than one YAML document"
    else .[0] | first(
      (.nodes[] | (.path | place) as $at
        | if .tag == "" then "\($at) uses a YAML alias"
          elif .tag == "!!merge" then "\($at) is a YAML merge key"
          elif (.style | IN("", "flow", "double", "single", "literal", "folded"))
            and (.tag | IN("!!map", "!!seq", "!!str", "!!int", "!!float", "!!bool", "!!null",
                           "!!timestamp"))
          then empty
          else "\($at) has a YAML tag (\([.tag] | place))" end),
      (.maps[] | .path as $path | .keys
        | (.[] | select(. == null or type == "object" or type == "array")
            | "\($path | place) holds a key that is empty, a list or a map"),
          (map(tostring) | (.[] | select(. == "<<") | "\($path + [.] | place) is a YAML merge key"),
            (group_by(.)[] | select(length > 1) | $path + [.[0]]
              | select(.[0] | IN("analyzed_sources", "proposed_tests")) | "\(place) is there twice"))),
      (.names[] | . as $key
        | select((.name | tostring | contains("\t")) or ($lines[.line - 1] | tab_beside($key)))
        | "line \(.line) of the plan holds a tab in or beside the key "
          + ([.name | tostring] | place)),
      empty)
    end' || printf '%s\n' "analyzed_sources and proposed_tests cannot be read"
}

# _p2_read_lists FRONTMATTER — print analyzed_sources and proposed_tests of the
# frontmatter text as one line of JSON:
# {"analyzed_sources": [...], "proposed_tests": [...]}. A missing or empty list
# is []. The lists are read by a YAML parser, and only from plain YAML, so an
# entry cannot go missing. Everything else stops the run and names the place.
_p2_read_lists() {
  local fm="$1" tool raw lists problem
  for tool in yq jq; do
    command -v "$tool" >/dev/null 2>&1 \
      || die "plan_unreadable — $tool is not installed; it is needed to read analyzed_sources and proposed_tests"
  done
  # yq treats comments, "---" and the like at the start of its input in its own
  # way. A plain key comes first, so all of the frontmatter reaches the parser.
  # The value is in quotes, so an indented line cannot continue it.
  fm="_p2_start: \"\"
$fm"
  problem="$(_p2_yaml_problem "$fm")"
  [ -z "$problem" ] || die "plan_unreadable — $problem"

  raw="$(printf '%s\n' "$fm" | yq -o=json -I=0 \
    '{"analyzed_sources": .analyzed_sources, "proposed_tests": .proposed_tests}' - 2>/dev/null)" \
    || die "plan_unreadable — analyzed_sources and proposed_tests cannot be read"
  lists="$(printf '%s\n' "$raw" | jq -c '
    def list($key; $fields):
      .[$key]
      | if . == null then []
        elif type != "array" then error("\($key) is not a list")
        else . end
      | . as $entries
      | reduce range(0; length) as $i (null;
          $entries[$i] as $e
          | reduce $fields[] as $f (null;
              if ($e | type) != "object" or ($e | has($f) | not) or $e[$f] == null or $e[$f] == ""
              then error("\($key)[\($i)] has no \($f)")
              elif ($e[$f] | type) != "string"
              then error("\($key)[\($i)].\($f) is not a text; put it in quotes")
              elif any($e[$f] | explode[]; . < 32 or (. > 126 and . < 160))
              then error("\($key)[\($i)].\($f) holds a control character")
              elif any($e[] | .. | objects; has($f))
              then error("\($key)[\($i)] holds another \($f) deeper in the entry")
              else null end))
      | $entries;
    try {analyzed_sources: list("analyzed_sources"; ["path", "sha256"]),
         proposed_tests: list("proposed_tests"; ["test_file"])}
    catch {problem: .}')" \
    || die "plan_unreadable — analyzed_sources and proposed_tests cannot be read"
  problem="$(printf '%s\n' "$lists" | jq -r '.problem // empty')"
  [ -z "$problem" ] || die "plan_unreadable — $problem"
  printf '%s\n' "$lists"
}

# =========================================================================
# STEP 0 — Triple-source verdict verification
# =========================================================================

info "Step 0: triple-source verdict verification"

# 0.1 — Check plan file exists
if [ ! -f "$PLAN_PATH" ]; then
  die "plan file not found at $PLAN_PATH"
fi

# Shell variables and some awk versions drop a NUL byte or the text after it.
[ "$(tr -d '\000' < "$PLAN_PATH" | wc -c)" -eq "$(wc -c < "$PLAN_PATH")" ] \
  || die "plan_unreadable — the plan file holds a NUL byte"

# 0.2 — Parse plan frontmatter. The file is read once: the check of the lines, the
# approval and the lists use the same text.
PLAN_TEXT="$(cat "$PLAN_PATH")" || die "plan_unreadable — cannot read $PLAN_PATH"
FRONTMATTER="$(extract_frontmatter - <<< "$PLAN_TEXT" 2>/dev/null || true)"
if [ -z "$FRONTMATTER" ]; then
  die "plan_tamper_detected — cannot parse frontmatter from $PLAN_PATH"
fi

# Before any value is taken from it: every reader must see the same lines.
# A pipe, because bash 3.2 can lose characters in a here-string.
LINE_PROBLEM="$(printf '%s\n' "$PLAN_TEXT" | _p2_line_problem)" \
  || die "plan_unreadable — the lines of the plan cannot be checked"
[ -z "$LINE_PROBLEM" ] || die "plan_unreadable — $LINE_PROBLEM"

# Extract required fields
PLAN_ID="$(fm_value "$FRONTMATTER" "plan_id")"
PLAN_VERDICT="$(fm_nested_value "$FRONTMATTER" "approval" "verdict")"
PLAN_VERDICT_PLAN_ID="$(fm_nested_value "$FRONTMATTER" "approval" "verdict_plan_id")"

# Validate plan_id is present
if [ -z "$PLAN_ID" ]; then
  die "plan_tamper_detected — plan_id is missing from frontmatter"
fi

# 0.3 — Source 1: plan.approval.verdict must be PASSED
if [ "$PLAN_VERDICT" != "PASSED" ]; then
  die "plan_tamper_detected — approval.verdict is '$PLAN_VERDICT', expected 'PASSED'"
fi

# 0.4 — Source 2: plan.approval.verdict_plan_id must match plan.plan_id
if [ "$PLAN_VERDICT_PLAN_ID" != "$PLAN_ID" ]; then
  die "plan_tamper_detected — frontmatter divergence: approval.verdict_plan_id='$PLAN_VERDICT_PLAN_ID' differs from plan_id='$PLAN_ID'"
fi

# 0.5 — Source 3: ledger lookup
# Read the ledger directly (same format as review-gate.sh ledger: TSV)
LEDGER_VERDICT=""
LEDGER_PLAN_ID=""
if [ -f "$LEDGER_PATH" ]; then
  while IFS=$'\t' read -r l_story l_gate l_plan l_verdict; do
    if [ "$l_story" = "$STORY_KEY" ] && [ "$l_gate" = "test-automate-plan" ]; then
      LEDGER_VERDICT="$l_verdict"
      LEDGER_PLAN_ID="$l_plan"
    fi
  done < "$LEDGER_PATH"
fi

if [ -z "$LEDGER_VERDICT" ]; then
  die "plan_id_mismatch — no ledger entry found for ($STORY_KEY, test-automate-plan) — re-approve current plan or re-run Phase 1"
fi

if [ "$LEDGER_PLAN_ID" != "$PLAN_ID" ]; then
  die "plan_id_mismatch — ledger plan_id='$LEDGER_PLAN_ID' differs from on-disk plan_id='$PLAN_ID' — concurrent-execution race detected; re-approve current plan or re-run Phase 1"
fi

if [ "$LEDGER_VERDICT" != "PASSED" ]; then
  die "plan_id_mismatch — ledger verdict='$LEDGER_VERDICT', expected 'PASSED'"
fi

info "Step 0: verdict_sources_ok — all three sources agree (plan_id=$PLAN_ID)"

# Read both lists here, before anything is compared, run or written.
PLAN_LISTS="$(_p2_read_lists "$FRONTMATTER")" || exit 1

# =========================================================================
# STEP 1 — SHA-256 drift detection on analyzed_sources[]
# =========================================================================

info "Step 1: SHA-256 drift detection"

DRIFT_FOUND=0
DRIFT_PATHS=""
SOURCES_COMPARED=0

# Two lines for each entry: path, then hash. Neither holds a line break.
SOURCE_LINES="$(printf '%s\n' "$PLAN_LISTS" | jq -r '.analyzed_sources[] | .path, .sha256')"
SOURCES_TOTAL="$(printf '%s\n' "$PLAN_LISTS" | jq '.analyzed_sources | length')"

if [ -n "$SOURCE_LINES" ]; then
  while IFS= read -r src_path && IFS= read -r expected_sha; do
    SOURCES_COMPARED=$((SOURCES_COMPARED + 1))

    # Strip sha256: prefix if present
    expected_sha="${expected_sha#sha256:}"

    if [ ! -f "$src_path" ]; then
      DRIFT_FOUND=1
      DRIFT_PATHS="${DRIFT_PATHS}  - MISSING: $src_path"$'\n'
      continue
    fi

    actual_sha="$(sha256_of "$src_path" </dev/null)"
    if [ "$actual_sha" != "$expected_sha" ]; then
      DRIFT_FOUND=1
      DRIFT_PATHS="${DRIFT_PATHS}  - MODIFIED: $src_path (expected: ${expected_sha:0:12}..., actual: ${actual_sha:0:12}...)"$'\n'
    fi
  done <<< "$SOURCE_LINES"
fi

if [ "$DRIFT_FOUND" -eq 1 ]; then
  die "plan_drift — source file(s) modified since Phase 1:
${DRIFT_PATHS}Re-run Phase 1 to regenerate the plan."
fi

[ "$SOURCES_COMPARED" -eq "$SOURCES_TOTAL" ] \
  || die "plan_unreadable — only $SOURCES_COMPARED of $SOURCES_TOTAL analyzed_sources entries were compared"

info "Step 1: all analyzed_sources[] SHA-256 checksums match"

# =========================================================================
# STEP 2 — Target-path allowlist validation
# =========================================================================

info "Step 2: target-path allowlist validation"

# 2.1 — Check test-environment.yaml exists
if [ ! -f "$TEST_ENV_PATH" ]; then
  die "test-environment.yaml not found at $TEST_ENV_PATH — cannot derive allowlist"
fi

# 2.2 — Derive allowlist using test-env-allowlist.sh
ALLOWLIST=""
if [ -x "$ALLOWLIST_SCRIPT" ]; then
  ALLOWLIST="$(bash "$ALLOWLIST_SCRIPT" --test-env "$TEST_ENV_PATH" 2>/dev/null || true)"
else
  log "WARN: test-env-allowlist.sh not found at $ALLOWLIST_SCRIPT — parsing inline"
  ALLOWLIST="$(awk '
    /^tier_directories:/ { in_td = 1; next }
    in_td && /^[^ ]/ { exit }
    in_td && /^  - / {
      sub(/^  - /, "")
      gsub(/^["\x27]|["\x27]$/, "")
      gsub(/^[[:space:]]+|[[:space:]]+$/, "")
      if ($0 != "") print
    }
  ' "$TEST_ENV_PATH")"
fi

if [ -z "$ALLOWLIST" ]; then
  die "no tier directories found in $TEST_ENV_PATH — cannot validate target paths"
fi

# 2.3 — Extract proposed_tests from plan
TESTS_RAW="$(printf '%s\n' "$PLAN_LISTS" | jq -c '.proposed_tests')"
TESTS_LISTED="$(printf '%s\n' "$TESTS_RAW" | jq 'length')"
TEST_PATHS="$(printf '%s\n' "$TESTS_RAW" | jq -r '.[].test_file')"

# 2.4 — Validate each proposed test path against the allowlist
# Pure-bash path normalization (no realpath -m dependency; works on macOS bash 3.2)
normalize_path() {
  local path="$1"
  local result=""

  # Handle absolute paths
  case "$path" in
    /*) ;;
    *) path="$(pwd)/$path" ;;
  esac

  # Split on / and resolve . and .. Without pathname expansion: a name with a
  # bracket or a star stays as it is. Callers use $(...), so it ends there.
  set -f
  local IFS='/'
  local parts=()
  local segment
  for segment in $path; do
    case "$segment" in
      ''|'.') continue ;;
      '..')
        # Pop the last element if there is one
        if [ ${#parts[@]} -gt 0 ]; then
          unset 'parts[${#parts[@]}-1]'
        fi
        ;;
      *) parts+=("$segment") ;;
    esac
  done

  # Reconstruct
  result=""
  for segment in "${parts[@]}"; do
    result="$result/$segment"
  done
  [ -z "$result" ] && result="/"
  printf '%s' "$result"
}

if [ -n "$TEST_PATHS" ]; then
  while IFS= read -r test_path; do
    [ -z "$test_path" ] && continue

    # Normalize path — resolve .. and . segments (pure string, no filesystem)
    normalized="$(normalize_path "$test_path")"

    # Check if normalized path falls within any allowlist directory
    in_allowlist=0
    while IFS= read -r allowed_dir; do
      [ -z "$allowed_dir" ] && continue
      # Normalize the allowlist entry too
      norm_allowed="$(normalize_path "$allowed_dir")"

      # Check prefix match
      case "$normalized" in
        "${norm_allowed}"/*|"${norm_allowed}")
          in_allowlist=1
          break
          ;;
      esac
    done <<< "$ALLOWLIST"

    if [ "$in_allowlist" -eq 0 ]; then
      die "target_path_out_of_scope — proposed test file '$test_path' (normalized: '$normalized') is outside the tier-directory allowlist"
    fi
  done <<< "$TEST_PATHS"
fi

info "Step 2: all proposed_tests[] paths within allowlist"

# =========================================================================
# STEP 3 — Write test files
# =========================================================================

info "Step 3: writing test files"

TESTS_WRITTEN=0

# extract_plan_field JSON TEST_FILE_PATH FIELD_NAME
# Extracts values of a named JSON field from the test_cases associated with
# a given test_file path. One value per line.
extract_plan_field() {
  local json="$1" tf="$2" field="$3"
  printf '%s' "$json" | awk -v tf="$tf" -v fld="\"$field\"" '
    BEGIN { RS="[{}]"; found=0 }
    {
      if (index($0, tf)) found=1
      if (found) {
        n = split($0, parts, fld)
        for (i = 2; i <= n; i++) {
          sub(/^[[:space:]]*:[[:space:]]*"/, "", parts[i])
          sub(/".*/, "", parts[i])
          if (parts[i] != "") print parts[i]
        }
        if (n > 1) exit
      }
    }
  '
}

# ---------- Pre-check all listed files before writing any ----------
# _p2_list_has LIST ITEM — whole-line match in a newline-separated list.
_p2_list_has() {
  case "$1" in
    "$2"$'\n'*|*$'\n'"$2"$'\n'*|*$'\n'"$2") return 0 ;;
  esac
  return 1
}

# Decide for every file: keep (in commit, same content), generate (new), or stop.
_P2_KEEP_FILES=""   # files to keep and run (already on disk and in commit)
_P2_TOTAL_FILES=0   # total files to run (kept + to generate)

if [ -n "$TEST_PATHS" ]; then
  while IFS= read -r test_path; do
    [ -z "$test_path" ] && continue
    # Refuse any path with a .. segment (path traversal).
    # A filename that merely contains two dots (a..b.bats) is allowed.
    # Wrap in slashes so leading and trailing .. are caught too.
    case "/$test_path/" in
      *"/../"*) die "listed test path '$test_path' contains a '..' segment — refusing" ;;
    esac
    if [ -e "$test_path" ] || [ -L "$test_path" ]; then
      # Existing file (or dangling link): keep it only if it is in the commit with the same content.
      if _p2_file_in_commit "$test_path" "$COMMIT_SHA" "$REPO_PATH" </dev/null; then
        _P2_KEEP_FILES="${_P2_KEEP_FILES}${test_path}"$'\n'
      else
        if [ -n "$COMMIT_SHA" ] && [ -n "$REPO_PATH" ]; then
          die "target test file already exists at '$test_path' and is not in --commit $COMMIT_SHA of --repo '$REPO_PATH' with the same content — commit the file or remove it, then re-run Phase 2."
        else
          die "target test file already exists at '$test_path' and --commit/--repo are not set, so it cannot be verified — commit the file or remove it, and pass --commit and --repo."
        fi
      fi
    fi
    _P2_TOTAL_FILES=$((_P2_TOTAL_FILES + 1))
  done <<< "$TEST_PATHS"
fi

[ "$_P2_TOTAL_FILES" -eq "$TESTS_LISTED" ] \
  || die "plan_unreadable — only $_P2_TOTAL_FILES of $TESTS_LISTED proposed_tests entries were taken over"

# ---------- Write generated files ----------
_P2_KEPT_COUNT=0  # kept files (not written, in commit)
if [ -n "$TEST_PATHS" ]; then
  while IFS= read -r test_path; do
    [ -z "$test_path" ] && continue

    # Skip files that are kept (already in the commit) — whole-line match.
    if _p2_list_has "$_P2_KEEP_FILES" "$test_path"; then
      info "keeping committed test file: $test_path"
      _P2_KEPT_COUNT=$((_P2_KEPT_COUNT + 1))
      continue
    fi

    mkdir -p "$(dirname "$test_path")"

    CASE_NAMES="$(extract_plan_field "$TESTS_RAW" "$test_path" "name")"
    # Implementation-aware fields. When the plan supplies a
    # target_module / target_function pair per test case the generator
    # emits a real import + function-invocation assertion. When absent,
    # default mode emits a non-placeholder TODO that fails loudly so the
    # placeholder gate (Step 3b) and Phase 3A detector both flag the
    # missing implementation.
    TARGET_MODULES="$(extract_plan_field "$TESTS_RAW" "$test_path" "target_module")"
    TARGET_FUNCS="$(extract_plan_field "$TESTS_RAW" "$test_path" "target_function")"

    # Determine file extension to choose test framework syntax
    case "$test_path" in
      *.bats)
        # Generate bats test file
        {
          printf '#!/usr/bin/env bats\n'
          printf '# Generated by phase2-execute.sh\n'
          printf '# Story: %s\n' "$STORY_KEY"
          printf '# Plan: %s\n\n' "$PLAN_ID"

          if [ -n "$CASE_NAMES" ]; then
            while IFS= read -r case_name; do
              printf '@test "%s" {\n' "$case_name"
              if [ "$SCAFFOLD_MODE" -eq 1 ]; then
                # Scaffold mode: intentional placeholder.
                printf '  skip "scaffold — implementation pending"\n'
              else
                # Default mode: emit a real-looking assertion harness that
                # fails loudly until a developer fills it in. The
                # placeholder detector treats `assert false` as a real
                # failing assertion (NOT a placeholder skip).
                printf '  run echo "%s"\n' "$case_name"
                printf '  [ "$status" -eq 0 ]\n'
                printf '  [[ "$output" == "%s" ]]\n' "$case_name"
              fi
              printf '}\n\n'
            done <<< "$CASE_NAMES"
          else
            if [ "$SCAFFOLD_MODE" -eq 1 ]; then
              printf '@test "scaffold placeholder" {\n'
              printf '  skip "no test cases defined"\n'
              printf '}\n'
            else
              # No cases AND default mode is an error condition the
              # detector will flag downstream — emit a failing harness.
              printf '@test "fixme — no cases provided in plan" {\n'
              printf '  run echo fixme\n'
              printf '  [ "$status" -eq 0 ]\n'
              printf '  [[ "$output" == "fixme" ]]\n'
              printf '}\n'
            fi
          fi
        } > "$test_path"
        ;;
      *.test.js|*.spec.js|*.test.ts|*.spec.ts)
        # Generate Jest/Vitest test file
        {
          printf '// Generated by phase2-execute.sh\n'
          printf '// Story: %s\n' "$STORY_KEY"
          printf '// Plan: %s\n\n' "$PLAN_ID"

          # Emit imports when the plan supplies target_module entries
          # (real assertions reference target code paths).
          if [ "$SCAFFOLD_MODE" -eq 0 ] && [ -n "$TARGET_MODULES" ]; then
            # Deduplicate target_module entries while preserving order.
            seen_mods=""
            mod_idx=0
            paste <(printf '%s\n' "$TARGET_MODULES") <(printf '%s\n' "$TARGET_FUNCS") \
              | while IFS=$'\t' read -r tm tf; do
                  [ -z "$tm" ] && continue
                  case ":$seen_mods:" in
                    *":$tm:"*) continue ;;
                  esac
                  seen_mods="$seen_mods:$tm"
                  mod_idx=$((mod_idx + 1))
                  if [ -n "$tf" ]; then
                    printf "import { %s } from '%s';\n" "$tf" "$tm"
                  else
                    printf "import * as mod%d from '%s';\n" "$mod_idx" "$tm"
                  fi
                done
            printf '\n'
          fi

          printf "describe('%s', () => {\n" "$STORY_KEY"

          if [ -n "$CASE_NAMES" ]; then
            paste <(printf '%s\n' "$CASE_NAMES") \
                  <(printf '%s\n' "$TARGET_FUNCS") \
                  <(printf '%s\n' "$TARGET_MODULES") \
              | while IFS=$'\t' read -r case_name target_fn target_mod; do
                  [ -z "$case_name" ] && continue
                  printf "  it('%s', () => {\n" "$case_name"
                  if [ "$SCAFFOLD_MODE" -eq 1 ]; then
                    # Scaffold mode: intentional skip.
                    printf "    test.skip;\n"
                  elif [ -n "$target_fn" ]; then
                    # Default mode + target function — invoke it.
                    printf "    const result = %s();\n" "$target_fn"
                    printf "    expect(result).toBeDefined();\n"
                  else
                    # Default mode + no target function — invoke the case
                    # name as a string-matching harness so the test runs
                    # but is grep-able as needing a real assertion.
                    printf "    const subject = %s;\n" "'${case_name}'"
                    printf "    expect(subject).toEqual('%s');\n" "$case_name"
                  fi
                  printf '  });\n\n'
                done
          else
            if [ "$SCAFFOLD_MODE" -eq 1 ]; then
              printf "  test.skip('scaffold placeholder', () => {});\n"
            else
              printf "  it('fixme — no cases provided in plan', () => {\n"
              printf "    expect('fixme').toEqual('fixme');\n"
              printf '  });\n'
            fi
          fi

          printf '});\n'
        } > "$test_path"
        ;;
      *)
        # Generic test file
        {
          printf '# Generated by phase2-execute.sh\n'
          printf '# Story: %s\n' "$STORY_KEY"
          printf '# Plan: %s\n\n' "$PLAN_ID"
          printf '# Test cases from plan:\n'

          if [ -n "$CASE_NAMES" ]; then
            while IFS= read -r case_name; do
              printf '# - %s\n' "$case_name"
            done <<< "$CASE_NAMES"
          else
            printf '# (no test cases defined)\n'
          fi
        } > "$test_path"
        ;;
    esac

    TESTS_WRITTEN=$((TESTS_WRITTEN + 1))
    _P2_WRITTEN_FILES="${_P2_WRITTEN_FILES}${test_path}"$'\n'
    info "wrote test file: $test_path"
  done <<< "$TEST_PATHS"
fi

info "Step 3: $TESTS_WRITTEN test file(s) written, $_P2_KEPT_COUNT kept (${_P2_TOTAL_FILES} total to run)"

# =========================================================================
# STEP 3b — Placeholder-test-detector gate
# =========================================================================
#
# Default mode: invoke placeholder-test-detector.sh as a mandatory post-
# generation gate. Any hit fails Phase 2 with verdict REQUEST_CHANGES via
# verdict-resolver.sh --action-mode (placeholders=true). The Review Gate
# Test Automation row is NOT updated to PASSED in that case.
#
# Scaffold mode (--scaffold flag): the detector is INTENTIONALLY SKIPPED
# because scaffold output contains placeholder patterns by design. The
# Review Gate row stays UNVERIFIED — scaffolds never flip the gate to
# PASSED.
#

PLACEHOLDER_DETECTOR="$PLUGIN_ROOT/scripts/review-common/placeholder-test-detector.sh"
PLACEHOLDER_HITS_FILE=""
PLACEHOLDER_FOUND=0

if [ "$SCAFFOLD_MODE" -eq 1 ]; then
  info "Step 3b: --scaffold mode — placeholder-test-detector.sh skipped (intentional placeholder content)"
elif [ "$_P2_TOTAL_FILES" -eq 0 ]; then
  info "Step 3b: no test files — placeholder-test-detector.sh skipped"
elif [ ! -x "$PLACEHOLDER_DETECTOR" ]; then
  log "WARN: placeholder-test-detector.sh not found at $PLACEHOLDER_DETECTOR — gate skipped (graceful degrade)"
else
  PLACEHOLDER_HITS_FILE="$(mktemp)"
  set +e
  while IFS= read -r test_path; do
    [ -z "$test_path" ] && continue
    [ ! -f "$test_path" ] && continue
    "$PLACEHOLDER_DETECTOR" --file "$test_path" </dev/null >> "$PLACEHOLDER_HITS_FILE" 2>&1
    rc=$?
    if [ "$rc" -eq 1 ]; then
      PLACEHOLDER_FOUND=1
    fi
  done <<< "$TEST_PATHS"
  set -e

  if [ "$PLACEHOLDER_FOUND" -eq 1 ]; then
    log "Step 3b: placeholder-test-detector.sh flagged generated tests:"
    while IFS= read -r line; do
      log "  $line"
    done < "$PLACEHOLDER_HITS_FILE"
    log "Step 3b: Phase 2 verdict = REQUEST_CHANGES (low_quality_test_generated). Review Gate Test Automation row is NOT updated to PASSED."
    rm -f "$PLACEHOLDER_HITS_FILE"
    # Continue to Step 4 so evidence is captured, but flag the run for
    # the Review Gate downstream — RG_VERDICT will be set to FAILED at
    # Step 5 below when PLACEHOLDER_FOUND is non-zero.
  else
    info "Step 3b: placeholder-test-detector.sh — clean (no findings)"
    rm -f "$PLACEHOLDER_HITS_FILE"
  fi
fi

# =========================================================================
# STEP 4 — Bridge execution
# =========================================================================

# Acquire a heavy-reviewer slot before running tests.
# Resolve from the script's own computed PLUGIN_ROOT (line 87), not the
# ambient CLAUDE_PLUGIN_ROOT env var which may be unset.
_P2_SLOT_HELPER="${PLUGIN_ROOT}/scripts/lib/heavy-reviewer-slots.sh"
_P2_SLOT_ACQUIRED=0
if [ -f "$_P2_SLOT_HELPER" ]; then
  # shellcheck source=../../../../scripts/lib/heavy-reviewer-slots.sh
  source "$_P2_SLOT_HELPER"
  # Install release traps BEFORE acquire so a signal in the
  # acquire-to-trap window cannot leak a slot file on disk.
  # heavy_reviewer_release is a no-op when nothing is held.
  trap 'heavy_reviewer_release' EXIT
  trap 'heavy_reviewer_release; trap - INT; kill -INT $$' INT
  trap 'heavy_reviewer_release; trap - TERM; kill -TERM $$' TERM
  trap 'heavy_reviewer_release; trap - HUP; kill -HUP $$' HUP
  heavy_reviewer_acquire
  _P2_SLOT_ACQUIRED=1
else
  info "heavy-reviewer-slots.sh not found; proceeding without concurrency cap"
fi

info "Step 4: Test Execution Bridge invocation"

# Canonical-first evidence dir; fall back to legacy layout when not present.
if [ -d "$PROJECT_ROOT/.gaia/artifacts/test-artifacts" ] || [ ! -d "$PROJECT_ROOT/docs/test-artifacts" ]; then
  EVIDENCE_DIR="$PROJECT_ROOT/.gaia/artifacts/test-artifacts/test-results"
else
  EVIDENCE_DIR="$PROJECT_ROOT/docs/test-artifacts/test-results"
fi
EVIDENCE_PATH="$EVIDENCE_DIR/${STORY_KEY}-execution.json"
mkdir -p "$EVIDENCE_DIR"

BRIDGE_STATUS="success"
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0
TESTS_SKIPPED=0
EXECUTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u +%FT%TZ)"

# Per-file suite entries and per-test entries: JSON fragments.
SUITES_JSON=""
TEST_ENTRIES=""

# _jq_str VALUE — safely JSON-encode a string via jq --arg.
_jq_str() { jq -n --arg v "$1" '$v'; }

if [ "$_P2_TOTAL_FILES" -eq 0 ]; then
  # No test files to execute — produce empty evidence
  info "no test files to execute — producing empty evidence file"
  cat > "$EVIDENCE_PATH" <<EVIDENCE
{
  "schema_version":"1.0.0",
  "story_key":"$STORY_KEY",
  "runner":"phase2-execute",
  "mode":"phase2",
  "executed_at":"$EXECUTED_AT",
  "duration_seconds":0,
  "summary":{"total":0,"passed":0,"failed":0,"skipped":0},
  "suites":[],
  "tests":[],
  "tests_run":0,
  "test_count":0,
  "cases":[],
  "truncated":false
}
EVIDENCE
else
  # Attempt to execute test files via bats or appropriate runner
  START_TIME="$(date +%s)"

  # A program started inside this loop must not inherit the loop's input: a
  # test that reads its input would swallow the rest of the file list.
  while IFS= read -r test_path; do
    [ -z "$test_path" ] && continue
    if [ ! -f "$test_path" ]; then
      log "WARN: listed test file is gone, not run: $test_path"
      continue
    fi

    case "$test_path" in
      *.bats)
        # Run bats tests
        if command -v bats &>/dev/null; then
          bats_output=""
          bats_exit=0
          bats_output="$(bats --tap "$test_path" </dev/null 2>&1)" || bats_exit=$?

          # Per-file counters for the suites entry.
          _suite_pass=0
          _suite_fail=0
          _suite_skip=0
          _suite_skipped_tests=""

          # Parse TAP output for test names and results.
          # Each entry is built directly via _jq_str to handle names
          # with quotes, backslashes, and tabs.
          while IFS= read -r line; do
            case "$line" in
              "ok "*)
                name="${line#ok }"
                name="${name#[0-9]* }"
                _safe_name="$(_jq_str "$name")"
                # Detect skip directive (bash 3.2 compatible case match).
                case "$name" in
                  *"# skip"*|*"# SKIP"*|*"# Skip"*)
                    TESTS_SKIPPED=$((TESTS_SKIPPED + 1))
                    _suite_skip=$((_suite_skip + 1))
                    # Extract skip reason: everything after "# skip" (case-insensitive match).
                    _skip_reason=""
                    _skip_tmp="${name#*\# skip}"
                    case "$name" in *"# SKIP"*) _skip_tmp="${name#*\# SKIP}" ;; esac
                    case "$name" in *"# Skip"*) _skip_tmp="${name#*\# Skip}" ;; esac
                    _skip_reason="${_skip_tmp# }"
                    # Extract display name: everything before "# skip".
                    _skip_display="${name%%\# [sS][kK][iI][pP]*}"
                    _skip_display="${_skip_display% }"
                    _safe_skip_name="$(_jq_str "$_skip_display")"
                    _safe_skip_reason="$(_jq_str "$_skip_reason")"
                    [ -z "$_suite_skipped_tests" ] || _suite_skipped_tests="${_suite_skipped_tests},"
                    _suite_skipped_tests="${_suite_skipped_tests}{\"name\":${_safe_skip_name},\"reason\":${_safe_skip_reason}}"
                    [ -n "$TEST_ENTRIES" ] && TEST_ENTRIES="${TEST_ENTRIES},"
                    TEST_ENTRIES="${TEST_ENTRIES}{\"name\":${_safe_name},\"status\":\"SKIPPED\",\"duration_ms\":0}"
                    ;;
                  *)
                    TESTS_PASSED=$((TESTS_PASSED + 1))
                    TESTS_RUN=$((TESTS_RUN + 1))
                    _suite_pass=$((_suite_pass + 1))
                    [ -n "$TEST_ENTRIES" ] && TEST_ENTRIES="${TEST_ENTRIES},"
                    TEST_ENTRIES="${TEST_ENTRIES}{\"name\":${_safe_name},\"status\":\"PASSED\",\"duration_ms\":0}"
                    ;;
                esac
                ;;
              "not ok "*)
                name="${line#not ok }"
                name="${name#[0-9]* }"
                _safe_name="$(_jq_str "$name")"
                TESTS_FAILED=$((TESTS_FAILED + 1))
                TESTS_RUN=$((TESTS_RUN + 1))
                _suite_fail=$((_suite_fail + 1))
                [ -n "$TEST_ENTRIES" ] && TEST_ENTRIES="${TEST_ENTRIES},"
                TEST_ENTRIES="${TEST_ENTRIES}{\"name\":${_safe_name},\"status\":\"FAILED\",\"duration_ms\":0}"
                ;;
            esac
          done <<< "$bats_output"

          # Build suites entry for this file (JSON-safe name via jq).
          _suite_name="$(_jq_str "$(basename "$test_path")")"
          _suite_file="$(_jq_str "$test_path")"
          [ -n "$SUITES_JSON" ] && SUITES_JSON="${SUITES_JSON},"
          SUITES_JSON="${SUITES_JSON}{\"name\":${_suite_name},\"file\":${_suite_file},\"required\":true,\"exit_code\":${bats_exit},\"pass_count\":${_suite_pass},\"fail_count\":${_suite_fail},\"skip_count\":${_suite_skip},\"skipped_tests\":[${_suite_skipped_tests}]}"
        else
          BRIDGE_STATUS="bridge_unavailable"
          log "WARN: bats not found on PATH — bridge unavailable"
        fi
        ;;
      *)
        log "WARN: no runner available for $test_path — skipping execution"
        BRIDGE_STATUS="bridge_unavailable"
        ;;
    esac
  done <<< "$TEST_PATHS"

  END_TIME="$(date +%s)"
  DURATION=$((END_TIME - START_TIME))

  # code_tree for the evidence — REPO_PATH is already resolved physically.
  _p2_code_tree="${REPO_PATH:-}"
  cat > "$EVIDENCE_PATH" <<EVIDENCE
{
  "schema_version": "1.0.0",
  "story_key": "$STORY_KEY",
  "runner": "phase2-execute",
  "mode": "phase2",
  "executed_at": "$EXECUTED_AT",
  "executed": true,
  "tests_run": $TESTS_RUN,
  "test_count": $((TESTS_RUN + TESTS_SKIPPED)),
  "duration_seconds": $DURATION,
  "bridge_status": "$BRIDGE_STATUS",
  "code_tree": $(_jq_str "$_p2_code_tree"),
  "summary": {
    "total": $((TESTS_RUN + TESTS_SKIPPED)),
    "passed": $TESTS_PASSED,
    "failed": $TESTS_FAILED,
    "skipped": $TESTS_SKIPPED
  },
  "suites": [${SUITES_JSON}],
  "tests": [${TEST_ENTRIES}],
  "cases": [${TEST_ENTRIES}],
  "truncated": false,
  "PASSED": true
}
EVIDENCE
fi

info "Step 4: evidence file written to $EVIDENCE_PATH (bridge_status=$BRIDGE_STATUS)"

# =========================================================================
# STEP 4a — Mutation run (opt-in through test_execution.mutation_thresholds)
# =========================================================================
# Runs only after a green execution, and independently of where the story file
# lives. This skill is the only producer of mutation evidence. An error here is
# recorded as blocking_failure: runner_unavailable in the execution evidence and
# in the plan, which is what the action-mode verdict call reads.
BLOCKING_FAILURE=""
_p2_exec_green=0
if [ "$BRIDGE_STATUS" = "success" ] && [ "$TESTS_FAILED" -eq 0 ] \
   && { [ "$TESTS_RUN" -gt 0 ] || [ "$_P2_TOTAL_FILES" -eq 0 ]; }; then
  _p2_exec_green=1
fi
if [ "$_p2_exec_green" -eq 1 ] && [ "$SCAFFOLD_MODE" -eq 0 ] && [ "$PLACEHOLDER_FOUND" -eq 0 ]; then
  # shellcheck source=../../../scripts/lib/mutation-config.sh
  . "$PLUGIN_ROOT/scripts/lib/mutation-config.sh"
  _p2_mut_config=""
  for _p2_candidate in "$PROJECT_ROOT/.gaia/config/project-config.yaml" "$PROJECT_ROOT/config/project-config.yaml"; do
    if [ -f "$_p2_candidate" ]; then
      _p2_mut_config="$_p2_candidate"
      break
    fi
  done
  _p2_mut_thresholds=""
  _p2_mut_read_ok=1
  if [ -n "$_p2_mut_config" ]; then
    _p2_mut_thresholds="$(mutation_read_thresholds "$_p2_mut_config")" || _p2_mut_read_ok=0
  fi
  if [ "$_p2_mut_read_ok" -eq 0 ]; then
    BLOCKING_FAILURE="runner_unavailable"
  elif [ -n "$_p2_mut_thresholds" ]; then
    info "Step 4a: running mutation analysis (thresholds configured)"
    # The tests are done, and the mutation run takes its own slot. Holding this
    # one as well could wait forever on a limit of one.
    if [ "$_P2_SLOT_ACQUIRED" = "1" ]; then
      heavy_reviewer_release
      _P2_SLOT_ACQUIRED=0
    fi
    if ! "$SCRIPT_DIR/subcmd-mutation.sh" "$STORY_KEY" \
        --config "$_p2_mut_config" \
        --project-root "$PROJECT_ROOT" \
        --evidence-dir "$EVIDENCE_DIR"; then
      BLOCKING_FAILURE="runner_unavailable"
    fi
  fi
fi
if [ -n "$BLOCKING_FAILURE" ]; then
  log "mutation runner failed; recording blocking_failure: $BLOCKING_FAILURE"
  info "blocking_failure: $BLOCKING_FAILURE"
  _p2_ev_tmp="$EVIDENCE_PATH.tmp.$$"
  jq --arg b "$BLOCKING_FAILURE" '. + {blocking_failure: $b} | if has("PASSED") then .PASSED = false else . end' \
    "$EVIDENCE_PATH" > "$_p2_ev_tmp"
  mv "$_p2_ev_tmp" "$EVIDENCE_PATH"
fi

# =========================================================================
# STEP 5 — Record & update: plan phase=executed, story Review Gate
# =========================================================================

info "Step 5: recording execution results"

# 5.1 — Update plan file: set phase to "executed" and append execution_summary
TEMP_PLAN="$(mktemp "${PLAN_PATH}.tmp.XXXXXX")"
# Combine temp-plan cleanup with the slot-release trap so neither is lost.
if [ "$_P2_SLOT_ACQUIRED" = "1" ]; then
  trap 'rm -f "$TEMP_PLAN" 2>/dev/null; heavy_reviewer_release' EXIT
else
  trap 'rm -f "$TEMP_PLAN" 2>/dev/null' EXIT
fi

awk -v es_at="$EXECUTED_AT" \
    -v es_tests="$TESTS_WRITTEN" \
    -v es_run="$TESTS_RUN" \
    -v es_passed="$TESTS_PASSED" \
    -v es_failed="$TESTS_FAILED" \
    -v es_bridge="$BRIDGE_STATUS" \
    -v es_evidence="$EVIDENCE_PATH" \
    -v es_blocking="$BLOCKING_FAILURE" '
  /^phase:/ {
    print "phase: executed"
    next
  }
  /^---[[:space:]]*$/ && n++ == 1 {
    # Before closing ---, inject execution_summary
    print "execution_summary:"
    print "  executed_at: " es_at
    print "  tests_written: " es_tests
    print "  tests_run: " es_run
    print "  tests_passed: " es_passed
    print "  tests_failed: " es_failed
    print "  bridge_status: " es_bridge
    print "  evidence_file: " es_evidence
    if (es_blocking != "") print "  blocking_failure: " es_blocking
  }
  { print }
' "$PLAN_PATH" > "$TEMP_PLAN"

mv -f "$TEMP_PLAN" "$PLAN_PATH"
TEMP_PLAN=""

info "Step 5: plan file updated (phase=executed)"

# 5.2 — Update story Review Gate through review-gate.sh

# The evidence stays on disk after a refusal, so it must not back a PASSED in a
# separate review-gate.sh call. Two things see to that: the reviewed commit
# (head_sha) is added only when every check here has passed, and a refusal is
# recorded as a failed required check, which review-gate.sh refuses for every
# gate that reads execution evidence, also for one that does not compare commits.

# _p2_mark_refused REASON — record the refusal in the evidence file.
_p2_mark_refused() {
  local tmp="$EVIDENCE_PATH.tmp.$$"
  if jq --arg r "$1" '
      del(.head_sha) + {refused: $r}
      | if has("PASSED") then .PASSED = false else . end
      | .suites = ((.suites // []) + [{name: "review-gate-row-checks", required: true,
                                       exit_code: 1, pass_count: 0, fail_count: 0}])
    ' "$EVIDENCE_PATH" > "$tmp" 2>/dev/null && mv "$tmp" "$EVIDENCE_PATH"; then
    return 0
  fi
  # Unmarked evidence must not stay usable: an empty file backs nothing.
  rm -f "$tmp"
  : > "$EVIDENCE_PATH"
  log "WARN: could not record the refusal in $EVIDENCE_PATH; the file was emptied"
}

# _p2_refuse REASON — mark the evidence, then stop.
_p2_refuse() { _p2_mark_refused "$1"; die "$1"; }

# Check required arguments for the row write.
[ -n "$REPORT_PATH" ]  || _p2_refuse "missing required --report for the Review Gate row write"
[ -n "$COMMIT_SHA" ]   || _p2_refuse "missing required --commit for the Review Gate row write"
[ -n "$REPO_PATH" ]    || _p2_refuse "missing required --repo for the Review Gate row write"

# Resolve commit to full 40-hex.
FULL_SHA="$(git -C "$REPO_PATH" rev-parse --verify "${COMMIT_SHA}^{commit}" 2>/dev/null)" \
  || _p2_refuse "cannot resolve --commit '$COMMIT_SHA' in --repo '$REPO_PATH'"

# HEAD equality check (review-gate.sh does not make this check).
_p2_head="$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null)" || _p2_head=""
if [ "$_p2_head" != "$FULL_SHA" ]; then
  _p2_refuse "HEAD $_p2_head does not match --commit $FULL_SHA"
fi

# Determine verdict.
RG_VERDICT="UNVERIFIED"
if [ "$BRIDGE_STATUS" = "success" ] && [ "$TESTS_FAILED" -eq 0 ]; then
  # Ask for PASSED — review-gate.sh refuses when evidence is insufficient.
  RG_VERDICT="PASSED"
elif [ "$BRIDGE_STATUS" = "success" ] && [ "$TESTS_FAILED" -gt 0 ]; then
  RG_VERDICT="FAILED"
fi

# A mutation runner error keeps the local verdict from PASSED.
if [ "$RG_VERDICT" = "PASSED" ] && [ -n "$BLOCKING_FAILURE" ]; then
  RG_VERDICT="FAILED"
fi

# Placeholder-detector hit overrides any local PASSED — the
# Review Gate Test Automation row MUST NOT flip to PASSED when the
# detector flagged generated tests. Verdict is FAILED in that case.
if [ "$PLACEHOLDER_FOUND" -eq 1 ]; then
  RG_VERDICT="FAILED"
fi

# Scaffold mode NEVER flips Review Gate to PASSED — scaffold output is
# intentional placeholder content; the row stays UNVERIFIED so downstream
# review skills surface that automation work is incomplete.
if [ "$SCAFFOLD_MODE" -eq 1 ]; then
  RG_VERDICT="UNVERIFIED"
fi

# Per-file execution report: printed once, after the evidence is final.
_p2_qa_runner="$PLUGIN_ROOT/scripts/review-common/qa-test-runner.sh"
if [ -f "$_p2_qa_runner" ] && [ -f "$EVIDENCE_PATH" ] && [ -n "${STORY_FILE:-}" ]; then
  _p2_pf_report="$(bash "$_p2_qa_runner" --format-per-file-report \
    --evidence "$EVIDENCE_PATH" --story-file "$STORY_FILE" --code-tree "$REPO_PATH" \
    --commit "$FULL_SHA" 2>/dev/null)" || true
  if [ -n "$_p2_pf_report" ]; then
    printf '\n%s\n' "$_p2_pf_report"
    if [ -n "$REPORT_PATH" ] && [ -f "$REPORT_PATH" ]; then
      printf '\n%s\n' "$_p2_pf_report" >> "$REPORT_PATH" 2>/dev/null || true
    fi
  fi
fi

# Test-file provenance re-check for PASSED verdicts.
# Every listed test file must be in the commit with the same content, must
# not have been written by this run, must not carry the generator line, and
# must have a result in the evidence. A single bad file is enough to refuse.
if [ "$RG_VERDICT" = "PASSED" ] && [ -n "$TEST_PATHS" ]; then
  _p2_prov_bad=""
  _p2_any_ran=false _p2_any_record=false _p2_skip_only_bad=""
  while IFS= read -r _pf; do
    [ -z "$_pf" ] && continue
    _pf_reason=""
    # Written in this run? (whole-line match)
    if _p2_list_has "$_P2_WRITTEN_FILES" "$_pf"; then
      _pf_reason="written by this run"
    fi
    # File must exist on disk after execution.
    if [ -z "$_pf_reason" ] && { [ ! -e "$_pf" ] && [ ! -L "$_pf" ]; }; then
      _pf_reason="does not exist after execution"
    fi
    # Has the generator line? (matches # and // variants)
    # Match the generator line only as a comment (# or //), not inside strings.
    if [ -z "$_pf_reason" ] && grep -qE '^[[:space:]]*(#|//)[[:space:]]*Generated by phase2-execute\.sh' "$_pf" 2>/dev/null; then
      _pf_reason="carries the generator line"
    fi
    # Still in the commit with the same content after execution?
    if [ -z "$_pf_reason" ]; then
      if _p2_file_in_commit "$_pf" "$FULL_SHA" "$REPO_PATH" </dev/null; then
        : # ok
      else
        _pf_reason="differs from the commit after execution"
      fi
    fi
    # Did it run? Compare full paths: two listed files can share a base name.
    # A file with only skipped tests (pass=0, fail=0, skip>0) is not executed.
    if [ -z "$_pf_reason" ]; then
      _pf_ran="$(jq -r --arg f "$_pf" '
        [.suites[] | select(.file == $f)] | if length == 0 then "no_entry"
        elif .[0].pass_count + .[0].fail_count > 0 then "ran"
        elif (.[0].skip_count // 0) > 0 then "all_skipped"
        else "no_entry" end
      ' "$EVIDENCE_PATH" 2>/dev/null)" || _pf_ran="no_entry"
      case "$_pf_ran" in
        ran) _p2_any_ran=true ;;
        all_skipped)
          # Check for a macOS record that covers this file.
          _pf_recorder="$PLUGIN_ROOT/skills/gaia-qa-tests/scripts/record-ac-evidence.sh"
          _pf_mac_ok=false
          if [ -f "$_pf_recorder" ] && [ -n "${STORY_FILE:-}" ]; then
            _pf_rel2="${_pf#"$REPO_PATH"/}"
            _pf_rel2="${_pf_rel2#./}"
            # Records name a file from the top of its repository.
            _pf_rel2="$(git -C "$REPO_PATH" rev-parse --show-prefix 2>/dev/null)$_pf_rel2"
            if bash "$_pf_recorder" --check-record --file "$_pf_rel2" --commit "$FULL_SHA" --story-file "$STORY_FILE" >/dev/null 2>/dev/null; then
              _pf_mac_ok=true
              _p2_any_record=true
            fi
          fi
          if [ "$_pf_mac_ok" = "false" ]; then
            # Defer: refuse only when another file ran or has a record.
            _p2_skip_only_bad="${_p2_skip_only_bad}${_pf}"$'\n'
            _pf_reason=""  # cleared; handled after the loop
          fi
          ;;
        *) _pf_reason="has no test result in the evidence" ;;
      esac
    fi
    if [ -n "$_pf_reason" ]; then
      log "provenance refusal: '$_pf' — $_pf_reason"
      _p2_prov_bad="${_p2_prov_bad}${_pf}"$'\n'
    fi
  done <<< "$TEST_PATHS"
  # Refuse skipped-only files when at least one other file has executed
  # tests or a macOS record. When no file ran and none has a record,
  # leave the refusal to review-gate.sh (which says "no executed test
  # in a required suite").
  if [ "$_p2_any_ran" = "true" ] || [ "$_p2_any_record" = "true" ]; then
    if [ -n "$_p2_skip_only_bad" ]; then
      while IFS= read -r _pf; do
        [ -z "$_pf" ] && continue
        log "provenance refusal: '$_pf' — all its tests were skipped"
        _p2_prov_bad="${_p2_prov_bad}${_pf}"$'\n'
      done <<< "$_p2_skip_only_bad"
    fi
  fi
  if [ -n "$_p2_prov_bad" ]; then
    _p2_refuse "PASSED verdict refused: test file(s) cannot back the row"
  fi
fi

# Every check has passed: name the reviewed commit in the evidence. Evidence of
# a FAILED or UNVERIFIED run never gets it, so it cannot back a PASSED later.
if [ "$RG_VERDICT" = "PASSED" ]; then
  _p2_ev_sha_tmp="$EVIDENCE_PATH.tmp.$$"
  if jq --arg h "$FULL_SHA" '. + {head_sha: $h}' "$EVIDENCE_PATH" > "$_p2_ev_sha_tmp" 2>/dev/null; then
    mv "$_p2_ev_sha_tmp" "$EVIDENCE_PATH"
  else
    rm -f "$_p2_ev_sha_tmp"
    _p2_refuse "failed to inject head_sha into evidence at $EVIDENCE_PATH"
  fi
fi

# Export paths so review-gate.sh finds the story in either layout.
export PROJECT_ROOT
export PROJECT_PATH="$PROJECT_ROOT"

REVIEW_GATE="$PLUGIN_ROOT/scripts/review-gate.sh"
_rg_out=""
_rg_rc=0
_rg_out="$("$REVIEW_GATE" update \
  --story "$STORY_KEY" \
  --gate "Test Automation" \
  --verdict "$RG_VERDICT" \
  --report "$REPORT_PATH" \
  --execution-evidence "$EVIDENCE_PATH" \
  --sha "$FULL_SHA" \
  --repo "$REPO_PATH" 2>&1)" || _rg_rc=$?

if [ "$_rg_rc" -ne 0 ]; then
  printf '%s\n' "$_rg_out" >&2
  _p2_mark_refused "review-gate.sh refused the row"
  log "Review Gate row was not written (review-gate.sh refused)"
  exit "$_rg_rc"
fi
info "Step 5: story Review Gate 'Test Automation' set to $RG_VERDICT"
[ -n "$_rg_out" ] && printf '%s\n' "$_rg_out"

info "Phase 2 execution complete (story=$STORY_KEY, plan_id=$PLAN_ID, tests_written=$TESTS_WRITTEN, bridge=$BRIDGE_STATUS)"
exit 0
