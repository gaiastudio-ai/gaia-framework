#!/usr/bin/env bash
# configured-tools.sh — read the `tools:` providers from project-config.yaml.
#
# One reader shared by tool-inventory.sh and finalize.sh, so both resolve the
# same project and the same configuration.
#
# Project root: --project-root, else CLAUDE_PROJECT_ROOT, else PROJECT_ROOT,
# else the working directory. Config: <root>/.gaia/config/project-config.yaml,
# else the legacy <root>/config/project-config.yaml.
#
# Prints one tab-separated line per configured provider:
#   <category> \t <provider> \t <placement> \t gate|scheduled
# and a first line "# config: <path>" (or "# config: none" when the project
# has no config file). No provider lines means no tools are configured.
#
# The config is parsed as YAML (quoted keys are fine). A config that cannot
# be read or parsed, a `tools:` value that is not a mapping, a category that
# is not a mapping with a non-empty provider name, or a malformed scheduled
# entry, or a placement that is not one of the schema's placement values, is
# an error: exit 1 with the reason on stderr. Only an absent or null value
# takes a default (no tools, no scheduled entries, the default placement). The reserved
# `aggregation` key holds settings, not a tool category, and is skipped.
#
# Exit codes: 0 — read (possibly no tools); 1 — error.

set -euo pipefail
LC_ALL=C
export LC_ALL

prog="gaia-test-strategy/configured-tools.sh"
die() { printf '%s: %s\n' "$prog" "$*" >&2; exit 1; }

ROOT="${CLAUDE_PROJECT_ROOT:-${PROJECT_ROOT:-$PWD}}"
while [ "$#" -gt 0 ]; do
  case "$1" in
    --project-root) ROOT="${2:-}"; shift 2 ;;
    -h|--help) printf 'Usage: %s [--project-root <dir>]\n' "$prog"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -d "$ROOT" ] || die "project root not found: $ROOT"

CONFIG=""
for c in "$ROOT/.gaia/config/project-config.yaml" "$ROOT/config/project-config.yaml"; do
  if [ -e "$c" ]; then CONFIG="$c"; break; fi
done
if [ -z "$CONFIG" ]; then
  printf '# config: none\n'
  exit 0
fi
[ -f "$CONFIG" ] && [ -r "$CONFIG" ] || die "cannot read $CONFIG"

command -v yq >/dev/null 2>&1 || die "yq is required to read $CONFIG"
command -v jq >/dev/null 2>&1 || die "jq is required to read $CONFIG"

doc="$(yq -o=json '.' "$CONFIG" 2>/dev/null)" || die "cannot parse $CONFIG as YAML"
[ -n "$doc" ] || doc="null"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONFIG_SCHEMA="$SCRIPT_DIR/../../../schemas/project-config.schema.json"
placements="$(jq -c '.definitions.testPlacement.enum' "$CONFIG_SCHEMA" 2>/dev/null)" \
  || die "cannot read the placement values from $CONFIG_SCHEMA"
[ -n "$placements" ] && [ "$placements" != "null" ] \
  || die "no placement values in $CONFIG_SCHEMA"

# Only an absent or null value takes a default; false, strings, numbers and
# other wrong types are errors.
rows="$(jq -r --argjson placements "$placements" '
  def bad($m): error($m);
  def placement($where; $default):
    if has("placement") and .placement != null then
      if (.placement | type) != "string" then bad("\($where).placement is not a name")
      elif ($placements | index(.placement)) == null
      then bad("\($where).placement \(.placement | tojson) is not one of \($placements | join(", "))")
      else .placement end
    else $default end;
  (if . == null then {} elif type == "object" then . else bad("the config is not a mapping") end)
  | (if has("tools") and .tools != null then .tools else {} end)
  | if type != "object" then bad("tools: is not a mapping") else . end
  | to_entries[]
  | select(.key != "aggregation")
  | .key as $cat
  | .value
  | if type != "object" then bad("tools.\($cat) is not a mapping")
    elif ((.provider | type) != "string") or (.provider == "")
    then bad("tools.\($cat).provider is missing or not a name")
    else . end
  | ([$cat, .provider, placement("tools.\($cat)"; "ci-pre-merge"), "gate"]),
    ((if has("scheduled") and .scheduled != null then .scheduled else [] end)
      | if type != "array" then bad("tools.\($cat).scheduled is not a list") else .[] end
      | if type == "string" and . != "" then [$cat, ., "ci-post-merge", "scheduled"]
        elif type == "object" and (.provider | type) == "string" and .provider != ""
        then [$cat, .provider, placement("tools.\($cat).scheduled entry"; "ci-post-merge"),
              "scheduled"]
        else bad("tools.\($cat).scheduled has an entry without a provider name") end)
  | @tsv
' <<<"$doc" 2>&1)" || die "invalid tools: in $CONFIG: ${rows#jq: error (at <stdin>:*): }"

printf '# config: %s\n' "$CONFIG"
[ -z "$rows" ] || printf '%s\n' "$rows"
