#!/usr/bin/env bash
# tool-inventory.sh — list the tools a test strategy must account for.
#
# Prints a markdown inventory with two tables:
#   1. Configured tools: every `tools.<category>` entry in project-config.yaml
#      (the gate provider and any scheduled providers), the adapter that runs
#      it, and its pipeline placement. A provider with no matching adapter is
#      shown as "no adapter".
#   2. Adapter registry: every adapter the plugin ships plus the project's own
#      adapters under .gaia/custom/adapters, grouped by category.
#
# The strategy author maps every configured tool and every relevant adapter
# category to a test level or quality gate, and states which categories are
# not covered and why.
#
# Usage:
#   tool-inventory.sh [--project-root <dir>]
#
# Exit codes:
#   0 — inventory printed
#   1 — caller error, an unreadable or invalid config, or an invalid or
#       unreadable adapter registry (the inventory never claims a partial list)

set -euo pipefail
LC_ALL=C
export LC_ALL

prog="gaia-test-strategy/tool-inventory.sh"
die() { printf '%s: %s\n' "$prog" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_SCRIPTS="$(cd "$SCRIPT_DIR/../../../scripts" && pwd)"

PROJECT_DIR="${CLAUDE_PROJECT_ROOT:-${PROJECT_ROOT:-$PWD}}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --project-root) PROJECT_DIR="${2:-}"; shift 2 ;;
    -h|--help) printf 'Usage: %s [--project-root <dir>]\n' "$prog"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -d "$PROJECT_DIR" ] || die "project root not found: $PROJECT_DIR"

command -v jq >/dev/null 2>&1 || die "jq is required but not on PATH"

# Configured tools, read with the same checked reader finalize.sh uses.
tools_tsv="$("$SCRIPT_DIR/configured-tools.sh" --project-root "$PROJECT_DIR")" \
  || die "could not read the configured tools"

# The registry is read in strict mode: an invalid or unreadable adapter is an
# error, never a silently shorter inventory.
CUSTOM_ROOT="${GAIA_CUSTOM_DIR:-$PROJECT_DIR/.gaia/custom}/adapters"
registry="$(CUSTOM_ADAPTERS_DIR="$CUSTOM_ROOT" "$PLUGIN_SCRIPTS/list-adapters.sh" --json)" \
  || die "could not read the adapter registry"

printf '# Tool inventory\n\n'
printf '## Configured tools\n\n'

configured_rows="$(printf '%s\n' "$tools_tsv" | sed '/^#/d' | jq -Rr --argjson reg "$registry" '
  def adapter_for($p):
    ([$reg[] | select(.name == $p and .source == "custom")]
     + [$reg[] | select(.name == $p)]
     + [$reg[] | select(.provider == $p)])
    | if length == 0 then "no adapter"
      else .[0] | (.name + (if .source == "custom" then " (project)" else "" end)) end;
  select(length > 0) | split("\t")
  | [.[0], (.[1] + (if .[3] == "scheduled" then " (scheduled)" else "" end)),
     adapter_for(.[1]), .[2]]
  | "| " + join(" | ") + " |"
')" || die "could not build the configured tools table"

if [ -z "$configured_rows" ]; then
  printf 'No tools are configured in project-config.yaml (`tools:` is absent or empty).\n'
  printf 'Map the adapter categories below to test levels and quality gates instead.\n\n'
else
  printf '| Category | Provider | Adapter | Placement |\n'
  printf '|---|---|---|---|\n'
  printf '%s\n\n' "$configured_rows"
fi

printf '## Adapter registry\n\n'
printf 'Shipped adapters, plus project adapters marked (project).\n\n'
printf '| Category | Adapters |\n'
printf '|---|---|\n'
jq -r '
  map(select(.shadowed | not))
  | group_by(.category)[]
  | "| " + .[0].category + " | "
    + (map(.name + (if .source == "custom" then " (project)" else "" end)) | join(", "))
    + " |"
' <<<"$registry"

# Shipped test tools that have no registry entry: mutation adapters (their own
# mutation-adapter.json) and other tool directories. Release publishing
# adapters (schema.yaml) and the brownfield onboarding battery are not part of
# a test strategy and are left out.
ADAPTERS_ROOT="$PLUGIN_SCRIPTS/adapters"
mutation=""
other=""
for d in "$ADAPTERS_ROOT"/*/; do
  name="$(basename "$d")"
  case "$name" in _*|brownfield) continue ;; esac
  [ -f "$d/adapter.json" ] && continue
  if [ -f "$d/mutation-adapter.json" ]; then
    mutation="${mutation:+$mutation, }$name"
  elif [ ! -f "$d/schema.yaml" ]; then
    other="${other:+$other, }$name"
  fi
done
[ -z "$mutation" ] || printf '| mutation | %s |\n' "$mutation"
[ -z "$other" ] || printf '| other | %s |\n' "$other"
