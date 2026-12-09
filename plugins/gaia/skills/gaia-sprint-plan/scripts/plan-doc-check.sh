#!/usr/bin/env bash
# plan-doc-check.sh — refuse a sprint plan document that was never written.
#
# Usage: plan-doc-check.sh --sprint-id <id>
#
# `sprint-state.sh init` seeds sprint-plan/<id>-plan.md as a placeholder stub
# (frontmatter `plan_status: stub`). /gaia-sprint-plan must replace it with
# the real plan in the same run. This check makes that a hard, testable
# condition instead of a prose promise. It is a structural check only; it does
# not judge the quality of the plan text.
#
# The plan document passes when:
#   * it exists and can be read;
#   * its frontmatter does not set `plan_status` to `stub` (plain or quoted);
#   * it carries no placeholder line (`_(not written yet)_`, or the older
#     `_(populated by /gaia-sprint-plan ...)_` text);
#   * its `## Goals` and `## Selected stories` sections each hold real body
#     text. A section ends at the next heading of level 1 or 2. Subheadings
#     (for example `### Phase 1`), blank lines, HTML comments and separator-only
#     lines (`---`, `***`, ...) do not count as body.
#
# Plan location: <impl>/sprint-plan/<id>-plan.md, where <impl> is resolved
# exactly as sprint-state.sh resolves it:
#   1. IMPLEMENTATION_ARTIFACTS when set;
#   2. otherwise, with root = PROJECT_ROOT, else CLAUDE_PROJECT_ROOT, else
#      PROJECT_PATH, else ".": <root>/.gaia/artifacts/implementation-artifacts
#      when that directory exists, else the legacy <root>/docs/implementation-artifacts.
#
# Any read or tool failure refuses; it is never read as "nothing found".
#
# Exit codes:
#   0 — the plan document is written
#   1 — missing, unreadable, still a stub, a required section is empty, or the
#       check could not be evaluated (reason on stderr)
#   2 — usage error

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="plan-doc-check.sh"
usage() { printf 'usage: %s --sprint-id <id>\n' "$SCRIPT_NAME" >&2; exit 2; }
fail() { printf '%s: FAIL: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

sprint_id=""
while [ $# -gt 0 ]; do
  case "$1" in
    --sprint-id) [ $# -ge 2 ] || usage; sprint_id="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) printf '%s: unknown argument: %s\n' "$SCRIPT_NAME" "$1" >&2; usage ;;
  esac
done
[ -n "$sprint_id" ] || usage
case "$sprint_id" in
  *[!A-Za-z0-9._-]*|.*) printf '%s: unsafe sprint id: %s\n' "$SCRIPT_NAME" "$sprint_id" >&2; exit 2 ;;
esac

# Same resolution as sprint-state.sh (read-only: nothing is exported or created).
impl_dir="${IMPLEMENTATION_ARTIFACTS:-}"
if [ -z "$impl_dir" ]; then
  _path="${PROJECT_PATH:-.}"
  _root="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${_path}}}"
  if [ -d "${_root:+${_root%/}/}.gaia/artifacts/implementation-artifacts" ]; then
    impl_dir="${_root:+${_root%/}/}.gaia/artifacts/implementation-artifacts"
  else
    impl_dir="${_root:+${_root%/}/}docs/implementation-artifacts"
  fi
fi
plan="${impl_dir%/}/sprint-plan/${sprint_id}-plan.md"

[ -e "$plan" ] || fail "sprint plan document missing: $plan"
[ -f "$plan" ] || fail "sprint plan path is not a regular file: $plan"
[ -r "$plan" ] || fail "cannot read sprint plan document: $plan"

# One awk pass prints exactly one verdict token. Its exit status and output are
# both checked, so an awk or read failure can never turn into a pass.
_rc=0
verdict="$(awk '
  BEGIN { fm = 0; stub = 0; ph = 0; sec = ""; g = 0; s = 0; incom = 0 }
  NR == 1 && $0 == "---" { fm = 1; next }
  fm == 1 {
    if ($0 == "---") { fm = 2; next }
    v = $0
    if (v ~ /^plan_status:/) {
      sub(/^plan_status:[ \t]*/, "", v)
      sub(/[ \t]+#.*$/, "", v)
      sub(/[ \t]+$/, "", v)
      if (v == "stub" || v == "\"stub\"" || v == "\047stub\047") stub = 1
    }
    next
  }
  {
    if ($0 ~ /_\((not written yet|populated by \/gaia-sprint-plan[^)]*)\)_/) ph = 1
    if (incom) {
      if (index($0, "-->") == 0) next
      incom = 0
      next
    }
    if ($0 ~ /^#+([ \t]|$)/) {
      if ($0 !~ /^###/) {
        t = $0
        sub(/^#+[ \t]*/, "", t)
        sub(/[ \t#]*$/, "", t)
        sec = ($0 ~ /^##/) ? t : ""
      }
      next
    }
    l = $0
    while ((i = index(l, "<!--")) > 0) {
      rest = substr(l, i + 4)
      j = index(rest, "-->")
      if (j == 0) { incom = 1; l = substr(l, 1, i - 1); break }
      l = substr(l, 1, i - 1) substr(rest, j + 3)
    }
    if (l ~ /^[ \t]*$/) next
    if (l ~ /^[ \t]*([-*_=][ \t]*)+$/) next
    if (sec == "Goals") g = 1
    else if (sec == "Selected stories") s = 1
  }
  END {
    if (stub) print "STUB"
    else if (ph) print "PLACEHOLDER"
    else if (!g) print "EMPTY:Goals"
    else if (!s) print "EMPTY:Selected stories"
    else print "OK"
  }
' "$plan")" || _rc=$?

[ "$_rc" -eq 0 ] || fail "could not evaluate the sprint plan document (awk exit $_rc): $plan"
case "$verdict" in
  OK) ;;
  STUB) fail "sprint plan document is still the init stub (plan_status: stub): $plan" ;;
  PLACEHOLDER) fail "sprint plan document still carries a placeholder line: $plan" ;;
  "EMPTY:Goals"|"EMPTY:Selected stories")
    fail "sprint plan section '## ${verdict#EMPTY:}' is missing or empty: $plan" ;;
  *) fail "could not evaluate the sprint plan document (unexpected result '$verdict'): $plan" ;;
esac

printf '%s: OK: %s\n' "$SCRIPT_NAME" "$plan"
exit 0
