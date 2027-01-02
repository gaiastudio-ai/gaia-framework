#!/usr/bin/env bash
# scanner-evidence.sh — scanner-first evidence collection for security reviews.
#
# Runs every configured security scanner adapter and writes the round's
# scanner evidence into a stable per-story, per-run directory. Other review
# steps (the security gate, the review-packet builder) read this evidence
# through the interface documented below.
#
# Stable interface (breaking changes require a coordination story):
#   Directory:  {story_dir}/scanner-evidence/{run-id}/
#   Manifest:   evidence-manifest.json
#     Fields: version, story, run_id, head_sha, older_entries, enabled, complete,
#             adapters[{name, category, state, failure_kind, skip_reason,
#                       fragment, sha256, error, scan}]
#     older_entries: false when this run has no evidence of this commit from
#             before. Register entries of older versions name no commit; those
#             of the run belong to another one then and do not count.
#     error:  null, or {exit_code, detail} of a failed scan: the exit code of
#             the tool (null when unknown) and the last part of its error
#             output.
#     scan:   null, or for osv-scanner {call_analysis: default|off,
#             first_failure: null|{exit_code, detail}, lockfiles_expected,
#             lockfiles_scanned, lockfiles_without_packages (scanned too),
#             lockfiles_not_supported, lockfiles_scanned_twice,
#             lockfiles_incomplete, lockfiles_not_counted,
#             packages_without_version, filtered: null|{count, by}, remedies}.
#             The packages of a lock file are compared with the report: in
#             "scanned_twice" some came from a second scan, in "incomplete"
#             some are still missing, in "not_counted" nobody compared them.
#             "filtered" are findings that a filter file of the project took
#             out, as the scanner says it; only for information. A remedy
#             is the way out for a lock file that the scanner does not read;
#             lockfiles_not_supported are those that another file stands in
#             for. "off" means that
#             the first try failed and the report comes from a second one
#             without call analysis. With osv-scanner 2.x there is also
#             filter_files: the filter files of the project that were read;
#             packages_not_looked_up: packages that it passed over. One without
#             a fixed version, one of an SBOM and an entry of a pom.xml, a
#             requirements.txt or a .NET project file is only named, any other
#             makes the run incomplete; packages_taken_out: packages of a lock file that a
#             filter file took out; packages_of_the_project: its own packages, for which
#             there is nothing to look up. Each only when there are any.
#             error also stands beside adapters when the run stopped before
#             any scanner was started: no diff base, or a listed file that
#             does not exist.
#   Fragments:  {adapter}.json (analysis-results shape). When the diff base
#               is known, every finding that carries a path and line gets
#               in_diff: true/false — whether it touches a line the story
#               added or changed. Findings with in_diff: false are kept in
#               the fragment but are not written to the findings register.
#   Exit codes: 0 = complete or turned off
#               1 = caller/config error
#               2 = incomplete (missing/errored scanners, no diff base, or a
#                   listed file that does not exist)
#   Stdout:     manifest path (on exit 0 or 2)
#
# Usage:
#   scanner-evidence.sh --story <key> --run-id <id> --repo <code-tree>

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="scanner-evidence.sh"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Navigate to the plugin scripts root: review-common/security -> scripts
PLUGIN_SCRIPTS="$(cd "$SCRIPT_DIR/../.." && pwd)"
# shellcheck source=SCRIPTDIR/../../lib/diff-base.sh
. "$PLUGIN_SCRIPTS/lib/diff-base.sh" || { printf 'scanner-evidence.sh: cannot load lib/diff-base.sh\n' >&2; exit 1; }
# shellcheck source=SCRIPTDIR/../../lib/scanner-report-check.sh
. "$PLUGIN_SCRIPTS/lib/scanner-report-check.sh" || { printf 'scanner-evidence.sh: cannot load lib/scanner-report-check.sh\n' >&2; exit 1; }
# An adapter that was copied out of the plugin finds the check through this.
export GAIA_SCANNER_REPORT_LIB="$PLUGIN_SCRIPTS/lib/scanner-report-check.sh"
PROBE="$PLUGIN_SCRIPTS/tool-availability-probe.sh"
BUILTIN_ADAPTERS="${BUILTIN_ADAPTERS_DIR:-$PLUGIN_SCRIPTS/adapters}"

die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

STORY_KEY=""
RUN_ID=""
REPO_PATH=""
FILE_LIST_OVERRIDE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --story)     STORY_KEY="$2"; shift 2 ;;
    --run-id)    RUN_ID="$2"; shift 2 ;;
    --repo)      REPO_PATH="$2"; shift 2 ;;
    --file-list) FILE_LIST_OVERRIDE="$2"; shift 2 ;;
    -h|--help)
      cat <<EOF
$SCRIPT_NAME — scanner-first evidence collection.
Usage:
  $SCRIPT_NAME --story <key> --run-id <id> --repo <code-tree>
               [--file-list <path>]
EOF
      exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$STORY_KEY" ] || die "--story required"
[ -n "$RUN_ID" ]    || die "--run-id required"
[ -n "$REPO_PATH" ] || die "--repo required"

# Validate run-id: safe directory name. Reject path separators, .., and empty.
[ -n "$RUN_ID" ] || die "run-id must not be empty"
case "$RUN_ID" in
  */*|*..*) die "invalid run-id (must not contain / or ..): $RUN_ID" ;;
esac
_safe_id="$(printf '%s' "$RUN_ID" | tr -d 'a-zA-Z0-9._-')"
[ -z "$_safe_id" ] || die "invalid run-id (must match [a-zA-Z0-9._-]+): $RUN_ID"

# Resolve the story directory.
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-$(pwd)}}}"
export PROJECT_ROOT

story_dir=""
if [ -x "$PLUGIN_SCRIPTS/resolve-story-file.sh" ]; then
  story_file="$("$PLUGIN_SCRIPTS/resolve-story-file.sh" "$STORY_KEY" 2>/dev/null)" || true
  if [ -n "$story_file" ] && [ -f "$story_file" ]; then
    story_dir="$(dirname "$story_file")"
  fi
fi
if [ -z "$story_dir" ]; then
  for candidate in \
    "$PROJECT_ROOT/.gaia/artifacts/implementation-artifacts"/epic-*/"$STORY_KEY"-*/story.md \
    "$PROJECT_ROOT/docs/implementation-artifacts/$STORY_KEY"-*.md; do
    if [ -f "$candidate" ]; then
      story_dir="$(dirname "$candidate")"
      break
    fi
  done
fi
[ -n "$story_dir" ] && [ -d "$story_dir" ] || die "cannot resolve story directory for $STORY_KEY"

# Evidence output directory.
EVIDENCE_DIR="$story_dir/scanner-evidence/$RUN_ID"

# ---------------------------------------------------------------------------
# Read the scanner-first config key at point of use.
# Only boolean false turns it off; absent or any other value means on.
# ---------------------------------------------------------------------------
_config_file="${PROJECT_CONFIG:-${PROJECT_ROOT}/.gaia/config/project-config.yaml}"
scanner_first_enabled="true"
if [ -f "$_config_file" ] && command -v yq >/dev/null 2>&1; then
  # Use yq -o=json to distinguish boolean false from string "false".
  _raw="$(yq -o=json '.review.scanner_first_enabled' "$_config_file" 2>/dev/null)" || _raw="null"
  # In JSON output, boolean false is the literal "false" (no quotes);
  # string "false" is "\"false\"". Only accept the boolean.
  if [ "$_raw" = "false" ]; then
    scanner_first_enabled="false"
  fi
fi

# ---------------------------------------------------------------------------
# Off switch: write disabled manifest and exit 0.
# ---------------------------------------------------------------------------
if [ "$scanner_first_enabled" = "false" ]; then
  mkdir -p "$EVIDENCE_DIR"
  manifest="$(jq -nc \
    --argjson version 1 \
    --arg story "$STORY_KEY" \
    --arg run_id "$RUN_ID" \
    --arg head_sha "" \
    '{version: $version, story: $story, run_id: $run_id, head_sha: $head_sha,
      enabled: false, complete: true, adapters: []}')"
  _tmp="$(mktemp "$EVIDENCE_DIR/evidence-manifest.json.XXXXXX")"
  printf '%s\n' "$manifest" > "$_tmp"
  mv "$_tmp" "$EVIDENCE_DIR/evidence-manifest.json"
  printf '%s\n' "$EVIDENCE_DIR/evidence-manifest.json"
  exit 0
fi

# ---------------------------------------------------------------------------
# Resolve the current head SHA.
# ---------------------------------------------------------------------------
head_sha=""
if command -v git >/dev/null 2>&1 && [ -d "$REPO_PATH/.git" ] || git -C "$REPO_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  head_sha="$(git -C "$REPO_PATH" rev-parse HEAD 2>/dev/null)" || head_sha=""
fi

# Does the evidence of this run that is there already belong to this commit?
older_entries="false"
if [ -n "$head_sha" ] && [ -f "$EVIDENCE_DIR/evidence-manifest.json" ]; then
  older_entries="$(jq --arg h "$head_sha" '.head_sha == $h and .older_entries != false' \
    "$EVIDENCE_DIR/evidence-manifest.json" 2>/dev/null)" || older_entries="false"
  [ "$older_entries" = "true" ] || older_entries="false"
fi

# ---------------------------------------------------------------------------
# Check for reusable evidence: same run-id, matching head_sha, all
# fragment hashes verify, and every adapter has a valid fragment.
# ---------------------------------------------------------------------------
_check_reusable() {
  local manifest_file="$EVIDENCE_DIR/evidence-manifest.json"
  [ -f "$manifest_file" ] || return 1
  local m_sha; m_sha="$(jq -r '.head_sha // ""' "$manifest_file" 2>/dev/null)" || return 1
  [ "$m_sha" = "$head_sha" ] && [ -n "$head_sha" ] || return 1
  local m_complete; m_complete="$(jq -r '.complete // false' "$manifest_file" 2>/dev/null)" || return 1
  [ "$m_complete" = "true" ] || return 1
  # The same scanners as configured now.
  local m_set; m_set="$(jq -r '.adapters[].name' "$manifest_file" 2>/dev/null | sort)" || return 1
  [ "$m_set" = "$(printf '%s\n' "${_scanner_set[@]}" | sort)" ] || return 1
  # An older version did not record which lock files were scanned, so a folder
  # that it left out is not noticed; the same when the packages of the lock
  # files were not counted. Scan again.
  ! jq -e '.adapters[] | select(.name == "osv-scanner" and .state == "available" and .scan.lockfiles_not_counted? == null)' \
    "$manifest_file" >/dev/null 2>&1 || return 1
  # Verify every fragment hash.
  local frag_name frag_sha256 frag_state
  while IFS=$'\t' read -r frag_name frag_sha256 frag_state; do
    [ -n "$frag_name" ] || continue
    local frag_path="$EVIDENCE_DIR/$frag_name"
    [ -f "$frag_path" ] || return 1
    local actual_sha; actual_sha="$(shasum -a 256 "$frag_path" | awk '{print $1}')"
    [ "$actual_sha" = "$frag_sha256" ] || return 1
    # Older versions recorded a crashed scan as passed. Scan that again.
    [ "$frag_state" = "available" ] || continue
    scanner_fragment_proven "${frag_name%.json}" "$frag_path" || return 1
  done < <(jq -r '.adapters[] | select(.fragment != null) | [.fragment, .sha256, .state] | @tsv' "$manifest_file" 2>/dev/null)
  return 0
}

# ---------------------------------------------------------------------------
# Resolve the scanner set.
# ---------------------------------------------------------------------------
_scanner_categories="sast secret-scan dep-audit"

# Read configured providers from tools section, filtering to scanner categories.
_scanner_set=()
_has_tools_section=false
if [ -f "$_config_file" ] && command -v yq >/dev/null 2>&1; then
  _configured_providers="$(yq -o=json '.tools // {}' "$_config_file" 2>/dev/null | \
    jq -r 'to_entries[] | select(.key != "aggregation") | .value.provider // empty' 2>/dev/null)" || _configured_providers=""
  if [ -n "$_configured_providers" ]; then
    _has_tools_section=true
    _custom_root="${GAIA_CUSTOM_DIR:-${PROJECT_ROOT}/.gaia/custom}/adapters"
    while IFS= read -r _prov; do
      [ -n "$_prov" ] || continue
      # Validate provider name: reject / and .. explicitly (exit 1).
      case "$_prov" in
        */*) die "provider name must not contain /: $_prov" ;;
        *..*) die "provider name must not contain ..: $_prov" ;;
      esac
      # Also reject any unsafe character.
      case "$_prov" in
        *[!a-z0-9._-]*)
          die "bad provider name in config: $_prov" ;;
      esac
      # Find the adapter directory.
      _adapter_dir=""
      if [ -d "$_custom_root/$_prov" ]; then
        _adapter_dir="$_custom_root/$_prov"
      elif [ -d "$BUILTIN_ADAPTERS/$_prov" ]; then
        _adapter_dir="$BUILTIN_ADAPTERS/$_prov"
      fi
      if [ -z "$_adapter_dir" ]; then
        die "configured provider resolves to no adapter directory: $_prov"
      fi
      # Check category — only scanner categories are included.
      _cat="$(jq -r '.category // ""' "$_adapter_dir/adapter.json" 2>/dev/null)" || _cat=""
      case " $_scanner_categories " in
        *" $_cat "*) _scanner_set+=("$_prov") ;;
      esac
    done <<< "$_configured_providers"
  fi
fi

# If no scanner-category providers were resolved (whether there is a tools
# section or not), fall back to the hardening defaults.
if [ "${#_scanner_set[@]}" -eq 0 ]; then
  _scanner_set=(semgrep osv-scanner)
fi

if _check_reusable; then
  printf '%s\n' "$EVIDENCE_DIR/evidence-manifest.json"
  exit 0
fi

# Custom adapter root (for the loop below).
_custom_root="${GAIA_CUSTOM_DIR:-${PROJECT_ROOT}/.gaia/custom}/adapters"

# ---------------------------------------------------------------------------
# Resolve the runtime profile.
# ---------------------------------------------------------------------------
_runtime_profile="subprocess"
if [ -f "$_config_file" ] && command -v yq >/dev/null 2>&1; then
  _runner="$(yq -r '.brownfield.tools.runner // "native"' "$_config_file" 2>/dev/null)" || _runner="native"
  [ "$_runner" = "docker" ] && _runtime_profile="container"
fi

# ---------------------------------------------------------------------------
# Build the file list from the story diff (not the whole repo).
# ---------------------------------------------------------------------------
_file_list_tmp="$(mktemp -t scanner-files-XXXXXX)"
_cleanup_files=("$_file_list_tmp")
_new_dir=""
_cleanup() {
  [ -z "$_new_dir" ] || rm -rf "${_new_dir:?}"
  for f in "${_cleanup_files[@]}"; do
    rm -f "$f" 2>/dev/null || true
  done
}
trap _cleanup EXIT

# _stop_incomplete <reason>: write an incomplete manifest without any scanner
# result and exit 2.
_stop_incomplete() {
  local manifest tmp
  mkdir -p "$EVIDENCE_DIR"
  manifest="$(scanner_jq -nc \
    --argjson version 1 \
    --arg story "$STORY_KEY" \
    --arg run_id "$RUN_ID" \
    --arg head_sha "$head_sha" \
    --arg detail "$1" \
    --argjson older "$older_entries" \
    '{version: $version, story: $story, run_id: $run_id, head_sha: $head_sha, older_entries: $older,
      enabled: true, complete: false, error: {exit_code: null, detail: $detail}, adapters: []}')"
  tmp="$(mktemp "$EVIDENCE_DIR/evidence-manifest.json.XXXXXX")"
  printf '%s\n' "$manifest" > "$tmp"
  mv "$tmp" "$EVIDENCE_DIR/evidence-manifest.json"
  printf '%s\n' "$EVIDENCE_DIR/evidence-manifest.json"
  exit 2
}

# Diff base for the story; stays empty when the file list is supplied or the
# repository is not a git work tree (no line filtering then).
_base=""

if [ -n "$FILE_LIST_OVERRIDE" ] && [ -r "$FILE_LIST_OVERRIDE" ]; then
  cp "$FILE_LIST_OVERRIDE" "$_file_list_tmp"
elif [ -d "$REPO_PATH" ]; then
  # Use the story's File List section from the story file, or fall back to
  # the diff against the merge base. The file list contains only the files
  # this story changed, not the whole repository.
  _story_file="$story_dir/story.md"
  if command -v git >/dev/null 2>&1 && git -C "$REPO_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    # Resolve the diff base (lib/diff-base.sh). A configured promotion-chain
    # branch is authoritative; otherwise the remote default branch, then
    # common names, each tried on origin and then locally. Only a repository
    # with no remote and no integration branch diffs from the empty tree
    # (all tracked files present at HEAD), and that wider scope is announced.
    _integration_branch=""
    if [ -f "$_config_file" ] && command -v yq >/dev/null 2>&1; then
      _integration_branch="$(yq -r '.ci_cd.promotion_chain[0].branch // ""' "$_config_file" 2>/dev/null)" || _integration_branch=""
    fi
    _remote_default=""
    if [ -z "$_integration_branch" ]; then
      _remote_default="$(git -C "$REPO_PATH" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|^refs/remotes/origin/||')" || _remote_default=""
    fi
    _resolve_rc=0
    _resolved="$(diff_base_resolve "$REPO_PATH" "$_integration_branch" "$_remote_default" main master staging)" || _resolve_rc=$?
    _base=""
    if [ "$_resolve_rc" -eq 0 ]; then
      _base_id="$(printf '%s\n' "$_resolved" | cut -f1)"
      case "$(printf '%s\n' "$_resolved" | cut -f2)" in
        empty-tree)
          _base="$_base_id"
          printf '%s: no integration branch and no remote; scanning all tracked files present at HEAD.\n' "$SCRIPT_NAME" >&2
          ;;
        *)
          # Diff from the merge base to HEAD: the story's changed files.
          # When HEAD is already on the integration branch (a merged
          # commit), the merge base is HEAD itself: diff against HEAD's
          # first parent instead, the same base the review packet uses.
          _base="$(git -C "$REPO_PATH" merge-base HEAD "$_base_id" 2>/dev/null)" || _base=""
          if [ -n "$_base" ]; then
            _parent_rc=0
            _parent_out="$(diff_base_first_parent_when_merged "$REPO_PATH" "$_base" HEAD)" || _parent_rc=$?
            if [ "$_parent_rc" -eq 0 ]; then
              _base="$_parent_out"
            else
              _base=""
              _resolved="$_parent_out"
              _resolve_rc="$_parent_rc"
            fi
          fi
          ;;
      esac
    fi
    if [ -n "$_base" ]; then
      # Only include files that exist (--diff-filter=d excludes deletions).
      # Without quotePath=false git writes names with accents as number codes.
      git -C "$REPO_PATH" -c core.quotePath=false diff --diff-filter=d --name-only "$_base"..HEAD 2>/dev/null > "$_file_list_tmp"
    fi
    # If no base could be resolved, the run is incomplete — never fall back
    # to another branch or to the whole repository.
    if [ -z "$_base" ]; then
      if [ "$_resolve_rc" -eq 0 ]; then
        _resolved="no merge base with the integration branch"
      fi
      printf '%s: cannot resolve diff base (%s). Run is incomplete.\n' "$SCRIPT_NAME" "$_resolved" >&2
      printf '%s: set ci_cd.promotion_chain[0].branch in project config, or create that branch on origin or locally.\n' "$SCRIPT_NAME" >&2
      _stop_incomplete "cannot resolve the diff base ($_resolved)"
    fi
  else
    find "$REPO_PATH" -type f 2>/dev/null | sed "s|^${REPO_PATH}/||" > "$_file_list_tmp"
  fi
fi

# ---------------------------------------------------------------------------
# A listed file that does not exist would be left out of the scan without a
# message, so it stops the run. That is also what happens to a name with a
# quote, a tab or a line break: git writes it in quotes, and no file has that
# name. A link without a target exists.
# ---------------------------------------------------------------------------
_gone=""
_gone_count=0
while IFS= read -r _line || [ -n "$_line" ]; do
  [ -n "$_line" ] || continue
  case "$_line" in /*) _path="$_line" ;; *) _path="$REPO_PATH/$_line" ;; esac
  if [ -e "$_path" ] || [ -L "$_path" ]; then continue; fi
  _gone_count=$((_gone_count + 1))
  [ "$_gone_count" -gt 10 ] || _gone="${_gone:+$_gone, }$_line"
done < "$_file_list_tmp"
if [ "$_gone_count" -gt 0 ]; then
  [ "$_gone_count" -le 10 ] || _gone="$_gone, ..."
  _gone="$_gone_count listed files do not exist: $_gone"
  printf '%s: HALT — %s\n' "$SCRIPT_NAME" "$_gone" >&2
  printf '  remediation: restore the files or commit their deletion; rename a file whose name holds a quote, a backslash, a tab or a line break\n' >&2
  _stop_incomplete "$_gone"
fi

# ---------------------------------------------------------------------------
# Changed line ranges of the story diff (path<TAB>first<TAB>last), used to
# tell findings on the story's own lines from findings on older lines of the
# same files. Only added or changed lines count; pure deletions add none.
# Every file in the diff also gets an empty marker range (first > last), so a
# finding is only called out-of-diff when its file is known to be in the diff.
# The lines of a hunk are counted and passed over: an added line can read like
# the header of another file.
# ---------------------------------------------------------------------------
_changed_ranges_json=""
if [ -n "$_base" ]; then
  _ranges_rc=0
  _ranges_tsv="$(git -C "$REPO_PATH" -c core.quotePath=false diff -U0 --no-color --no-ext-diff \
      --src-prefix=a/ --dst-prefix=b/ --diff-filter=d "$_base"..HEAD 2>/dev/null | awk '
    /^\\/ { next }
    inside > 0 { inside--; next }
    /^\+\+\+ / {
      p = substr($0, 5)
      if (p == "/dev/null") { p = "" } else { sub(/^b\//, "", p); printf "%s\t1\t0\n", p }
      next
    }
    /^@@ / {
      n = split($2, a, ",")
      inside = (n > 1) ? a[2] + 0 : 1
      h = $3; sub(/^\+/, "", h)
      n = split(h, a, ",")
      first = a[1] + 0
      count = (n > 1) ? a[2] + 0 : 1
      inside += count
      if (count > 0 && p != "") printf "%s\t%d\t%d\n", p, first, first + count - 1
    }')" || _ranges_rc=$?
  if [ "$_ranges_rc" -eq 0 ]; then
    _changed_ranges_json="$(printf '%s\n' "$_ranges_tsv" | jq -Rsc '
      [split("\n")[] | select(length > 0) | split("\t")
       | {path: .[0], first: (.[1] | tonumber), last: (.[2] | tonumber)}]')" || _changed_ranges_json=""
  fi
  if [ -z "$_changed_ranges_json" ]; then
    printf '%s: WARN: cannot read the story diff hunks; findings are not filtered by changed lines\n' "$SCRIPT_NAME" >&2
  fi
fi

# _mark_in_diff <fragment>: add in_diff to each finding that has a path and a
# line. A finding is in the diff when its line span overlaps a changed range
# of the same file. Findings without a location, or in a file the diff does
# not name (for example a path written differently), are left as they are and
# stay registered.
_mark_in_diff() {
  local frag="$1" out
  [ -n "$_changed_ranges_json" ] || return 0
  jq -e '(.findings // []) | any(.path? != null and .path != "" and .line? != null)' "$frag" >/dev/null 2>&1 || return 0
  out="$(scanner_jq -c --argjson ranges "$_changed_ranges_json" '
    .findings |= map(
      if (.path? // "") != "" and .line? != null then
        ((.path | sub("^\\./"; ""))) as $p
        | (.line | tonumber) as $s
        | ((.end_line // .line) | tonumber) as $e
        | if ([$ranges[] | select(.path == $p)] | length) == 0 then .
          else .in_diff = ([$ranges[] | select(.path == $p and .first <= $e and .last >= $s)] | length > 0)
          end
      else . end)' "$frag" 2>/dev/null)" || return 0
  local tmp; tmp="$(mktemp "$frag.XXXXXX")"
  printf '%s\n' "$out" > "$tmp"
  mv "$tmp" "$frag"
}

# ---------------------------------------------------------------------------
# Build SEMGREP_EXTRA_RULE_CONFIGS from the shipped and project rule libraries.
# ---------------------------------------------------------------------------
_shipped_lib="$PLUGIN_SCRIPTS/lint-rules"
_custom_dir="${GAIA_CUSTOM_DIR:-${PROJECT_ROOT}/.gaia/custom}"
_project_lib="$_custom_dir/lint-rules"

_extra_rule_configs=""
_se_parse_errors=""
for _lib_dir in "$_shipped_lib" "$_project_lib"; do
  [ -d "$_lib_dir" ] || continue
  _lib_real="$(cd "$_lib_dir" 2>/dev/null && pwd -P)" || continue
  for _rule_dir in "$_lib_dir"/*/; do
    [ -d "$_rule_dir" ] || continue
    # Containment: rule directory must resolve inside its library.
    _rule_real="$(cd "$_rule_dir" 2>/dev/null && pwd -P)" || continue
    case "$_rule_real" in "$_lib_real"/*) ;; *) continue ;; esac
    if [ -f "$_rule_dir/rule.yml" ]; then
      # Containment: rule file itself must not be a symlink escaping the library.
      if [ -L "$_rule_dir/rule.yml" ]; then
        _rf_real=""
        if command -v readlink >/dev/null 2>&1; then
          _rf_real="$(readlink -f "$_rule_dir/rule.yml" 2>/dev/null)" || _rf_real=""
        fi
        if [ -n "$_rf_real" ]; then
          case "$_rf_real" in "$_lib_real"/*) ;; *) continue ;; esac
        fi
      fi
      # Validate the rule parses before including it (skip with warning on error).
      if command -v semgrep >/dev/null 2>&1; then
        if ! semgrep --config "$_rule_dir/rule.yml" --validate >/dev/null 2>&1; then
          _rule_name="$(basename "$_rule_dir")"
          printf '%s: WARN: skipping rule %s — failed semgrep --validate\n' "$SCRIPT_NAME" "$_rule_name" >&2
          _se_parse_errors="${_se_parse_errors:+$_se_parse_errors,}\"${_rule_name}\""
          continue
        fi
      fi
      _extra_rule_configs="${_extra_rule_configs:+$_extra_rule_configs:}${_rule_dir}rule.yml"
    fi
  done
done
export SEMGREP_EXTRA_RULE_CONFIGS="$_extra_rule_configs"

# ---------------------------------------------------------------------------
# Collect evidence: run each adapter from the repo directory.
# ---------------------------------------------------------------------------
mkdir -p "$EVIDENCE_DIR"
# Adapters write here, so a result of an earlier run is never taken for theirs.
_new_dir="$(mktemp -d "$EVIDENCE_DIR/.new-XXXXXX")"
adapters_json="[]"
all_complete=true
_record="$(mktemp -t scanner-record-XXXXXX)"
_probe_err="$(mktemp -t scanner-detail-XXXXXX)"
_cleanup_files+=("$_record" "$_probe_err")

for _adapter_name in "${_scanner_set[@]}"; do
  # Resolve adapter directory.
  _adapter_dir=""
  if [ -d "$_custom_root/$_adapter_name" ]; then
    _adapter_dir="$_custom_root/$_adapter_name"
  elif [ -d "$BUILTIN_ADAPTERS/$_adapter_name" ]; then
    _adapter_dir="$BUILTIN_ADAPTERS/$_adapter_name"
  fi
  if [ -z "$_adapter_dir" ] || [ ! -f "$_adapter_dir/adapter.json" ]; then
    printf '%s: adapter directory not found: %s\n' "$SCRIPT_NAME" "$_adapter_name" >&2
    exit 1
  fi

  _category="$(jq -r '.category // ""' "$_adapter_dir/adapter.json" 2>/dev/null)" || _category=""

  # Fragment output file.
  _frag_file="$_new_dir/${_adapter_name}.json"

  # Run the probe with --output passthrough, from the repo directory.
  # The adapter writes the tool's exit code, error output and scan details to
  # _record.
  _probe_json=""
  _probe_rc=0
  : > "$_record"
  if _probe_json="$(cd "$REPO_PATH" && GAIA_SCANNER_RECORD_OUT="$_record" "$PROBE" --adapter-dir "$_adapter_dir" --file-list "$_file_list_tmp" \
                     --runtime-profile "$_runtime_profile" --output "$_frag_file" 2>/dev/null)"; then
    _probe_rc=0
  else
    _probe_rc=$?
  fi

  _state="$(printf '%s' "$_probe_json" | jq -r '.state // "ran_and_errored"' 2>/dev/null)" || _state="ran_and_errored"
  _failure_kind="$(printf '%s' "$_probe_json" | jq -r '.failure_kind // null' 2>/dev/null)" || _failure_kind="null"
  _skip_reason="$(printf '%s' "$_probe_json" | jq -r '.skip_reason // null' 2>/dev/null)" || _skip_reason="null"

  # For not_applicable: check if the adapter wrote a skip fragment.
  if [ "$_state" = "not_applicable" ] && [ ! -f "$_frag_file" ]; then
    jq -nc --arg name "$_adapter_name" --arg reason "$_skip_reason" \
      '{name: $name, status: "not_applicable", reason: $reason, findings: []}' > "$_frag_file"
  fi

  # Check the fragment for not_applicable status. Adapters (e.g. osv-scanner)
  # may write a fragment with status: not_applicable and exit 0; the probe then
  # reports state: available. Read the fragment to pick up that status.
  if [ -f "$_frag_file" ] && [ "$_state" = "available" ]; then
    _frag_status="$(jq -r '.status // ""' "$_frag_file" 2>/dev/null)" || _frag_status=""
    if [ "$_frag_status" = "not_applicable" ]; then
      _state="not_applicable"
      _frag_reason="$(jq -r '.reason // ""' "$_frag_file" 2>/dev/null)" || _frag_reason=""
      if [ -n "$_frag_reason" ]; then
        _skip_reason="$_frag_reason"
      fi
    fi
  fi

  # A fragment that says passed without a readable report is a failed scan,
  # also when the adapter is a project's own copy of an older version.
  if [ -f "$_frag_file" ] && [ "$_state" = "available" ] \
     && ! scanner_fragment_proven "$_adapter_name" "$_frag_file"; then
    _state="ran_and_errored"
    _failure_kind="no_valid_report"
  fi

  # Mark findings outside the story's changed lines (before hashing).
  if [ -f "$_frag_file" ] && [ "$_state" = "available" ]; then
    _mark_in_diff "$_frag_file"
  fi

  # Compute fragment hash — only if fragment exists and is valid JSON.
  _frag_sha256=""
  _frag_basename=""
  if [ -f "$_frag_file" ]; then
    if jq . "$_frag_file" >/dev/null 2>&1; then
      _frag_sha256="$(shasum -a 256 "$_frag_file" | awk '{print $1}')"
      _frag_basename="${_adapter_name}.json"
    else
      # Fragment is present but not valid JSON — treat as incomplete.
      _state="ran_and_errored"
      _failure_kind="invalid_fragment"
    fi
  elif [ "$_state" = "available" ]; then
    # Available adapter but no fragment — incomplete.
    _state="ran_and_errored"
    _failure_kind="missing_fragment"
  fi
  if [ -f "$_frag_file" ]; then mv "$_frag_file" "$EVIDENCE_DIR/${_adapter_name}.json"; fi

  # Why it failed, and how it scanned.
  _error_json="null"
  if [ "$_state" = "ran_and_errored" ]; then
    _error_json="$(jq -c '.error // null' "$_record" 2>/dev/null)" || _error_json="null"
    if [ -z "$_error_json" ] || [ "$_error_json" = "null" ]; then
      printf '%s' "$_probe_json" | jq -r '.error_detail // ""' > "$_probe_err" 2>/dev/null || true
      _detail="$(scanner_error_tail "$_probe_err")"
      _error_json="$(scanner_jq -nc --arg d "${_detail:-$_failure_kind}" '{exit_code: null, detail: $d}')"
    fi
  fi
  jq -e . "$_record" >/dev/null 2>&1 || printf 'null\n' > "$_record"

  # Completeness: available and not_applicable with valid fragment are complete.
  case "$_state" in
    available|not_applicable) ;;
    *)
      all_complete=false
      printf '%s: HALT — adapter %s: state=%s' "$SCRIPT_NAME" "$_adapter_name" "$_state" >&2
      if [ "$_failure_kind" != "null" ] && [ -n "$_failure_kind" ]; then
        printf ', failure_kind=%s' "$_failure_kind" >&2
      fi
      if [ "$_error_json" != "null" ]; then
        printf ' — %s' "$(printf '%s' "$_error_json" | jq -r '.detail')" >&2
      fi
      printf '\n' >&2
      _remedies="$(jq -r '.scan.remedies? // [] | .[]' "$_record" 2>/dev/null)" || _remedies=""
      if [ "$_adapter_dir" = "$BUILTIN_ADAPTERS/checkov" ]; then
        printf '  remediation: checkov is not supported in this version: take it out of tools.<category>.provider or name another scanner there\n' >&2
      elif [ -n "$_remedies" ]; then
        printf '%s\n' "$_remedies" | sed 's/^/  remediation: /' >&2
      else
        printf '  remediation: install %s, set brownfield.tools.runner: docker, change tools.<category>.provider, or turn scanner-first off with review.scanner_first_enabled: false\n' "$_adapter_name" >&2
      fi
      ;;
  esac

  # The run goes on, but it must not look like a full scan.
  if [ "$_state" = "available" ]; then
    _passed_over="$(jq -c --arg n "$_adapter_name" '{name: $n, state: "available", scan: .scan?}' "$_record" \
      | scanner_scan_notes | grep '^[0-9]* packages\{0,1\} not looked up: ' || true)"
    [ -z "$_passed_over" ] || printf '%s: adapter %s: %s\n' "$SCRIPT_NAME" "$_adapter_name" "$_passed_over" >&2
  fi

  # Append to adapters array.
  adapters_json="$(printf '%s' "$adapters_json" | scanner_jq -c \
    --arg name "$_adapter_name" \
    --arg category "$_category" \
    --arg state "$_state" \
    --arg fk "$_failure_kind" \
    --arg sr "$_skip_reason" \
    --arg frag "$_frag_basename" \
    --arg sha "$_frag_sha256" \
    --argjson error "$_error_json" \
    --slurpfile record "$_record" \
    '. + [{
      name: $name,
      category: $category,
      state: $state,
      failure_kind: (if $fk == "null" or $fk == "" then null else $fk end),
      skip_reason: (if $sr == "null" or $sr == "" then null else $sr end),
      fragment: (if $frag == "" then null else $frag end),
      sha256: (if $sha == "" then null else $sha end),
      error: $error,
      scan: ($record[0].scan? // null)
    }]')"
done

# ---------------------------------------------------------------------------
# Write the manifest atomically with a unique temp file (concurrency-safe).
# ---------------------------------------------------------------------------
complete_bool="true"
exit_code=0
if [ "$all_complete" = "false" ]; then
  complete_bool="false"
  exit_code=2
fi

# Build skipped_rules JSON array from rules that failed validation.
_skipped_rules_json="[]"
if [ -n "$_se_parse_errors" ]; then
  _skipped_rules_json="[${_se_parse_errors}]"
  # A skipped rule is a silent omission — do not report complete:true.
  complete_bool="false"
  exit_code=2
fi

manifest="$(scanner_jq -nc \
  --argjson version 1 \
  --arg story "$STORY_KEY" \
  --arg run_id "$RUN_ID" \
  --arg head_sha "$head_sha" \
  --argjson enabled true \
  --argjson complete "$complete_bool" \
  --argjson adapters "$adapters_json" \
  --argjson skipped_rules "$_skipped_rules_json" \
  --argjson older "$older_entries" \
  '{version: $version, story: $story, run_id: $run_id, head_sha: $head_sha, older_entries: $older,
    enabled: $enabled, complete: $complete, adapters: $adapters,
    skipped_rules: $skipped_rules}')"

_tmp="$(mktemp "$EVIDENCE_DIR/evidence-manifest.json.XXXXXX")"
printf '%s\n' "$manifest" > "$_tmp"
mv "$_tmp" "$EVIDENCE_DIR/evidence-manifest.json"

# ---------------------------------------------------------------------------
# Write scanner findings to the findings register.
# Only when the evidence is complete — incomplete scans keep their HALT and
# do not pollute the register with partial data. A register write failure
# marks the run incomplete: a finding that never reaches the register would
# be invisible to the verdict resolver, which is fail-open.
# ---------------------------------------------------------------------------
_findings_register="$SCRIPT_DIR/scanner-findings-register.sh"
if [ "$complete_bool" = "true" ] && [ -x "$_findings_register" ]; then
  _reg_rc=0
  "$_findings_register" --story "$STORY_KEY" --manifest "$EVIDENCE_DIR/evidence-manifest.json" || _reg_rc=$?
  if [ "$_reg_rc" -ne 0 ]; then
    printf '%s: findings register write failed (rc=%d) — marking run incomplete\n' "$SCRIPT_NAME" "$_reg_rc" >&2
    exit_code=2
    # Rewrite the manifest with complete=false so the reuse path does not
    # skip the register step on a re-run with the same run id.
    manifest="$(jq -c '.complete = false' "$EVIDENCE_DIR/evidence-manifest.json")"
    _tmp="$(mktemp "$EVIDENCE_DIR/evidence-manifest.json.XXXXXX")"
    printf '%s\n' "$manifest" > "$_tmp"
    mv "$_tmp" "$EVIDENCE_DIR/evidence-manifest.json"
  fi
fi

printf '%s\n' "$EVIDENCE_DIR/evidence-manifest.json"
exit "$exit_code"
