#!/usr/bin/env bash
# plan-doc-check.sh — refuse a sprint plan document that was never written.
#
# Usage: plan-doc-check.sh --sprint-id <id>
#
# `sprint-state.sh init` seeds sprint-plan/<id>-plan.md as a placeholder stub
# (frontmatter `plan_status: stub`). /gaia-sprint-plan must replace it with
# the real plan in the same run. This check makes that a hard, testable
# condition instead of a prose promise.
#
# The plan document passes when:
#   * it exists;
#   * its frontmatter does not carry `plan_status: stub`;
#   * it carries no placeholder line (`_(not written yet)_`, or the older
#     `_(populated by /gaia-sprint-plan ...)_` text);
#   * its `## Goals` and `## Selected stories` sections are not empty.
#
# Plan location: ${IMPLEMENTATION_ARTIFACTS}/sprint-plan/<id>-plan.md, with the
# same fallback sprint-state.sh uses when IMPLEMENTATION_ARTIFACTS is unset.
#
# Exit codes:
#   0 — the plan document is written
#   1 — missing, still a stub, or a required section is empty (reason on stderr)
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

impl_dir="${IMPLEMENTATION_ARTIFACTS:-${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/artifacts/implementation-artifacts}"
plan="${impl_dir%/}/sprint-plan/${sprint_id}-plan.md"

[ -f "$plan" ] || fail "sprint plan document missing: $plan"

# Frontmatter stub marker (only inside the leading --- block).
if awk 'NR==1 && $0!="---"{exit 1} NR>1 && $0=="---"{exit 1} /^plan_status:[[:space:]]*stub[[:space:]]*$/{found=1; exit 0} END{exit !found}' "$plan"; then
  fail "sprint plan document is still the init stub (plan_status: stub): $plan"
fi

if grep -qE '_\((not written yet|populated by /gaia-sprint-plan[^)]*)\)_' "$plan"; then
  fail "sprint plan document still carries a placeholder line: $plan"
fi

# section_has_body <heading>: true when the section holds a non-blank line.
section_has_body() {
  awk -v h="## $1" '
    $0 == h { in_s = 1; next }
    in_s && /^## / { exit }
    in_s && /[^[:space:]]/ { found = 1; exit }
    END { exit !found }
  ' "$plan"
}

for section in "Goals" "Selected stories"; do
  section_has_body "$section" || fail "sprint plan section '## $section' is missing or empty: $plan"
done

printf '%s: OK: %s\n' "$SCRIPT_NAME" "$plan"
exit 0
