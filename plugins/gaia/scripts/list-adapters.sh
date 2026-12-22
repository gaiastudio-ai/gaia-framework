#!/usr/bin/env bash
# list-adapters.sh — backs the /gaia-list-tools query skill.
#
# Purpose
#   Enumerate every tool adapter discoverable under the built-in and
#   project-local adapter roots, group rows by `category` (the canonical
#   adapter.json field), and emit a deterministic table. Each row carries
#   name, version-range, provider, runtime-profile, an availability slot,
#   and a precedence badge:
#       [custom]    — adapter resolved from CUSTOM_ADAPTERS_DIR
#       [shadowed]  — built-in adapter shadowed by a same-named custom one
#       (none)      — built-in adapter, not shadowed
#
# The script is read-only — it never writes to either adapter root.
#
# Environment
#   BUILTIN_ADAPTERS_DIR     Override the built-in adapter root (default:
#                            <plugin>/scripts/adapters).
#   CUSTOM_ADAPTERS_DIR      Override the project-local adapter root
#                            (default: <project-root>/custom/adapters).
#   GAIA_LIST_TOOLS_SKIP_PROBE
#                            When set to "1", skip the availability probe
#                            and emit "unknown" in the availability slot.
#                            Used by the bats fixtures so tests do not
#                            depend on the host PATH.
#
# Exit codes
#   0  — enumeration succeeded (an empty result is also exit 0)
#   1  — caller error (e.g. unreadable adapter root)
# =============================================================================

set -euo pipefail
LC_ALL=C
export LC_ALL

prog="list-adapters.sh"
warn() { printf '%s: %s\n' "$prog" "$*" >&2; }

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PLUGIN_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

BUILTIN_ROOT="${BUILTIN_ADAPTERS_DIR:-$PLUGIN_DIR/scripts/adapters}"
# Default custom root: project-root is two levels above the plugin dir
# (gaia-framework/plugins/gaia → gaia-framework). For native installs this resolves
# correctly; consumers override via CUSTOM_ADAPTERS_DIR when needed.
# Prefer .gaia/custom/adapters/ over the legacy custom/adapters/ when both
# exist. Legacy fallback retained during the transition window.
_PROJECT_ROOT_HERE="$(cd "$PLUGIN_DIR/../.." 2>/dev/null && pwd)"
if [ -d "$_PROJECT_ROOT_HERE/.gaia/custom/adapters" ]; then
  DEFAULT_CUSTOM_ROOT="$_PROJECT_ROOT_HERE/.gaia/custom/adapters"
else
  DEFAULT_CUSTOM_ROOT="$_PROJECT_ROOT_HERE/custom/adapters"
fi
CUSTOM_ROOT="${CUSTOM_ADAPTERS_DIR:-$DEFAULT_CUSTOM_ROOT}"

if ! command -v jq >/dev/null 2>&1; then
  warn "jq is required but not found in PATH"
  exit 1
fi

# --json prints the registry as a JSON array instead of the table:
#   [{name, category, version, provider, runtime_profile, availability,
#     source: "built-in"|"custom", shadowed: bool}, ...]
# --json is strict (fail closed): a missing or unreadable shipped root, a
# project root that exists but cannot be read, or adapter metadata that is
# not valid JSON or breaks adapter.schema.json is an error (exit 1), never a
# silently shorter list. --strict applies the same rules to the table.
OUTPUT_FORMAT="table"
STRICT=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) OUTPUT_FORMAT="json"; STRICT=1; shift ;;
    --strict) STRICT=1; shift ;;
    -h|--help)
      printf 'Usage: %s [--json] [--strict]\n' "$prog"
      exit 0 ;;
    *) warn "unknown argument: $1"; exit 1 ;;
  esac
done

die() { warn "$*"; exit 1; }

SCHEMA_FILE="$PLUGIN_DIR/scripts/adapters/_schema/adapter.schema.json"

if [ "$STRICT" -eq 1 ]; then
  { [ -d "$BUILTIN_ROOT" ] && [ -r "$BUILTIN_ROOT" ] && [ -x "$BUILTIN_ROOT" ]; } \
    || die "shipped adapter root missing or unreadable: $BUILTIN_ROOT"
  if [ -e "$CUSTOM_ROOT" ]; then
    { [ -d "$CUSTOM_ROOT" ] && [ -r "$CUSTOM_ROOT" ] && [ -x "$CUSTOM_ROOT" ]; } \
      || die "project adapter root exists but cannot be read: $CUSTOM_ROOT"
  fi
  [ -r "$SCHEMA_FILE" ] || die "adapter schema not readable: $SCHEMA_FILE"
fi

# _metadata_error <adapter-dir> — print why adapter.json is invalid, or
# nothing when it is valid. Not JSON is always invalid; in strict mode the
# required fields, their types and the category / runtime-profile values
# are checked against adapter.schema.json.
_metadata_error() {
  local d="$1"
  if ! jq -e 'type == "object"' "$d/adapter.json" >/dev/null 2>&1; then
    printf 'adapter.json is not a JSON object'
    return
  fi
  [ "$STRICT" -eq 1 ] || return 0
  # Checks every property adapter.schema.json defines: type, enum, minLength,
  # minimum and array item type.
  jq -r --slurpfile s "$SCHEMA_FILE" '
    def jtype: if type == "number" and (. == floor) then "integer" else type end;
    def typeok($want): (jtype) as $t | $t == $want or ($want == "number" and $t == "integer");
    . as $a | $s[0] as $sc
    | ([$sc.required[] as $k | select(($a | has($k)) | not) | "missing " + $k]
       + [ $sc.properties | to_entries[] | .key as $k | .value as $p
           | select($a | has($k)) | $a[$k] as $v
           | if ($p.type != null) and ($v | typeok($p.type) | not)
               then "\($k) is not a \($p.type)"
             elif ($p.enum != null) and (($p.enum | index($v)) == null)
               then "\($k) has unknown value \($v | tojson)"
             elif ($p.minLength != null) and (($v | length) < $p.minLength)
               then "\($k) is empty"
             elif ($p.minimum != null) and ($v < $p.minimum)
               then "\($k) is below \($p.minimum)"
             elif ($p.items.type != null) and ([$v[] | select(typeok($p.items.type) | not)] | length > 0)
               then "\($k) has an entry that is not a \($p.items.type)"
             else empty end ])
    | join(", ")' "$d/adapter.json" 2>/dev/null || printf 'adapter.json could not be checked'
}

# _discover_adapters <root> — set DISCOVERED to the adapter names under
# <root>. An adapter is a direct child directory whose name does not begin
# with '_' and that holds an adapter.json (other directories, such as
# mutation or publishing tools, are deliberately not registry adapters).
# Runs in the current shell so a strict-mode error stops the script; in
# strict mode a child directory that cannot be read or searched, or an
# adapter.json that is not a readable file, is an error.
DISCOVERED=()
_discover_adapters() {
  local root="$1" d base
  DISCOVERED=()
  [ -d "$root" ] || return 0
  for d in "$root"/*; do
    [ -e "$d" ] || continue
    [ -d "$d" ] || continue
    base="$(basename "$d")"
    case "$base" in
      _*) continue ;;
    esac
    if [ "$STRICT" -eq 1 ]; then
      { [ -r "$d" ] && [ -x "$d" ]; } || die "adapter directory cannot be read: $d"
      if [ -e "$d/adapter.json" ]; then
        { [ -f "$d/adapter.json" ] && [ -r "$d/adapter.json" ]; } \
          || die "adapter.json cannot be read: $d/adapter.json"
      fi
    fi
    [ -f "$d/adapter.json" ] || continue
    DISCOVERED+=("$base")
  done
}

# _read_field <adapter-dir> <field> — extract a top-level field from
# adapter.json. Empty string when the field is absent. A read failure is an
# error in strict mode and an empty string otherwise.
_read_field() {
  local d="$1" f="$2" v
  if v="$(jq -r --arg f "$f" '.[$f] // ""' "$d/adapter.json" 2>/dev/null)"; then
    printf '%s' "$v"
  elif [ "$STRICT" -eq 1 ]; then
    return 1
  fi
}

_probe_availability() {
  local adapter_dir="$1"
  if [ "${GAIA_LIST_TOOLS_SKIP_PROBE:-0}" = "1" ]; then
    printf 'unknown'
    return
  fi
  local probe="$PLUGIN_DIR/scripts/tool-availability-probe.sh"
  if [ ! -x "$probe" ]; then
    printf 'unknown'
    return
  fi
  # Empty file-list invokes the not_applicable / project-scope path on
  # adapters that need files. Acceptable for a quick at-listing slot;
  # consumers run the full probe via review-skill workflows.
  local empty_list; empty_list="$(mktemp)"
  : > "$empty_list"
  local out
  out="$("$probe" --adapter-dir "$adapter_dir" --file-list "$empty_list" --timeout 1 2>/dev/null || true)"
  rm -f "$empty_list"
  local state
  state="$(printf '%s' "$out" | jq -r '.state // "unknown"' 2>/dev/null || printf 'unknown')"
  case "$state" in
    available)            printf 'available' ;;
    expected_and_missing) printf 'unavailable' ;;
    ran_and_errored)      printf 'degraded' ;;
    not_applicable)       printf 'available' ;;
    *)                    printf 'unknown' ;;
  esac
}

# Build a tab-delimited row table in memory:
#   category \t name \t version \t provider \t runtime-profile \t availability \t badge
ROWS=()

# Collect built-in adapters first so we know which names a custom adapter shadows.
declare -a BUILTIN_NAMES=()
declare -a CUSTOM_NAMES=()
# Only custom adapters with valid metadata shadow a shipped adapter.
declare -a VALID_CUSTOM_NAMES=()

_discover_adapters "$BUILTIN_ROOT"
BUILTIN_NAMES=("${DISCOVERED[@]:-}")
_discover_adapters "$CUSTOM_ROOT"
CUSTOM_NAMES=("${DISCOVERED[@]:-}")

_is_in() {
  local needle="$1"; shift
  local item
  for item in "$@"; do [ "$item" = "$needle" ] && return 0; done
  return 1
}

# Custom rows
for name in "${CUSTOM_NAMES[@]:-}"; do
  [ -n "$name" ] || continue
  d="$CUSTOM_ROOT/$name"
  err="$(_metadata_error "$d")"
  if [ -n "$err" ]; then
    [ "$STRICT" -eq 0 ] || die "invalid project adapter $name: $err"
    warn "skipping malformed adapter.json under custom/: $name"
    continue
  fi
  VALID_CUSTOM_NAMES+=("$name")
  cat="$(_read_field "$d" category)" || die "cannot read category of $name"
  ver="$(_read_field "$d" version-range)" || die "cannot read version-range of $name"
  prov="$(_read_field "$d" provider)" || die "cannot read provider of $name"
  rp="$(_read_field "$d" runtime-profile)" || die "cannot read runtime-profile of $name"
  avail="$(_probe_availability "$d")"
  ROWS+=("${cat:-uncategorized}	$name	$ver	$prov	$rp	$avail	[custom]")
done

# Built-in rows (mark shadowed if a same-named custom exists)
for name in "${BUILTIN_NAMES[@]:-}"; do
  [ -n "$name" ] || continue
  d="$BUILTIN_ROOT/$name"
  err="$(_metadata_error "$d")"
  [ -z "$err" ] || [ "$STRICT" -eq 0 ] || die "invalid shipped adapter $name: $err"
  if [ -n "$err" ]; then
    warn "skipping malformed adapter.json under built-in: $name"
    continue
  fi
  cat="$(_read_field "$d" category)" || die "cannot read category of $name"
  ver="$(_read_field "$d" version-range)" || die "cannot read version-range of $name"
  prov="$(_read_field "$d" provider)" || die "cannot read provider of $name"
  rp="$(_read_field "$d" runtime-profile)" || die "cannot read runtime-profile of $name"
  avail="$(_probe_availability "$d")"
  badge=""
  if _is_in "$name" "${VALID_CUSTOM_NAMES[@]:-}"; then
    badge="[shadowed]"
  fi
  ROWS+=("${cat:-uncategorized}	$name	$ver	$prov	$rp	$avail	$badge")
done

if [ "$OUTPUT_FORMAT" = "json" ]; then
  if [ "${#ROWS[@]}" -eq 0 ]; then
    printf '[]\n'
    exit 0
  fi
  printf '%s\n' "${ROWS[@]}" | sort -t$'\t' -k1,1 -k2,2 | jq -Rsc '
    split("\n") | map(select(length > 0) | split("\t"))
    | map({
        name: .[1], category: .[0], version: .[2], provider: .[3],
        runtime_profile: .[4], availability: .[5],
        source: (if .[6] == "[custom]" then "custom" else "built-in" end),
        shadowed: (.[6] == "[shadowed]")
      })'
  exit 0
fi

if [ "${#ROWS[@]}" -eq 0 ]; then
  printf 'No adapters found.\n'
  printf '  Searched: %s\n' "$BUILTIN_ROOT"
  printf '            %s\n' "$CUSTOM_ROOT"
  printf '  Add adapters under either root and re-run /gaia-list-tools.\n'
  exit 0
fi

# Sort: by category (col 1), then by name (col 2). LC_ALL=C above pins this.
sorted="$(printf '%s\n' "${ROWS[@]}" | sort -t$'\t' -k1,1 -k2,2)"

printf 'Adapter                Version          Provider              Runtime       Availability   Badge\n'
printf '====================================================================================================\n'

current_cat=""
while IFS=$'\t' read -r cat name ver prov rp avail badge; do
  if [ "$cat" != "$current_cat" ]; then
    printf '\n[category: %s]\n' "$cat"
    current_cat="$cat"
  fi
  printf '  %-22s %-16s %-21s %-13s %-14s %s\n' \
    "$name" "$ver" "$prov" "$rp" "$avail" "$badge"
done <<<"$sorted"

exit 0
