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
#   1 — caller error, unreadable config, or yq/jq missing while tools are set

set -euo pipefail
LC_ALL=C
export LC_ALL

prog="gaia-test-strategy/tool-inventory.sh"
die() { printf '%s: %s\n' "$prog" "$*" >&2; exit 1; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_SCRIPTS="$(cd "$SCRIPT_DIR/../../../scripts" && pwd)"

PROJECT_DIR="${CLAUDE_PROJECT_ROOT:-${PROJECT_ROOT:-.}}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --project-root) PROJECT_DIR="${2:-}"; shift 2 ;;
    -h|--help) printf 'Usage: %s [--project-root <dir>]\n' "$prog"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -d "$PROJECT_DIR" ] || die "project root not found: $PROJECT_DIR"

command -v jq >/dev/null 2>&1 || die "jq is required but not on PATH"

CONFIG=""
for c in "$PROJECT_DIR/.gaia/config/project-config.yaml" "$PROJECT_DIR/config/project-config.yaml"; do
  if [ -f "$c" ]; then CONFIG="$c"; break; fi
done

CUSTOM_ROOT="${GAIA_CUSTOM_DIR:-$PROJECT_DIR/.gaia/custom}/adapters"
registry="$(CUSTOM_ADAPTERS_DIR="$CUSTOM_ROOT" "$PLUGIN_SCRIPTS/list-adapters.sh" --json)" \
  || die "could not read the adapter registry"

tools_json="{}"
if [ -n "$CONFIG" ] && grep -Eq '^tools:' "$CONFIG"; then
  command -v yq >/dev/null 2>&1 || die "yq is required to read tools: from $CONFIG"
  tools_json="$(yq -o=json '.tools // {}' "$CONFIG" 2>/dev/null)" \
    || die "could not parse tools: in $CONFIG"
  [ -n "$tools_json" ] && [ "$tools_json" != "null" ] || tools_json="{}"
fi

printf '# Tool inventory\n\n'
printf '## Configured tools\n\n'

configured_rows="$(jq -r --argjson reg "$registry" '
  def adapter_for($p):
    ([$reg[] | select(.name == $p and .source == "custom")]
     + [$reg[] | select(.name == $p)]
     + [$reg[] | select(.provider == $p)])
    | if length == 0 then "no adapter"
      else .[0] | (.name + (if .source == "custom" then " (project)" else "" end)) end;
  to_entries
  | map(select(.key != "aggregation" and (.value | type) == "object"))
  | sort_by(.key)[]
  | .key as $cat | .value as $v
  | ( (if ($v.provider // "") != "" then
        [[$cat, $v.provider, adapter_for($v.provider), ($v.placement // "ci-pre-merge")]]
       else [] end)
      + [ ($v.scheduled // [])[]
          | (if type == "string" then {provider: .} else . end)
          | select((.provider // "") != "")
          | [$cat, (.provider + " (scheduled)"), adapter_for(.provider),
             (.placement // "ci-post-merge")] ] )[]
  | "| " + join(" | ") + " |"
' <<<"$tools_json")"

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
