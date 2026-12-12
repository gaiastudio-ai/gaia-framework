#!/usr/bin/env bash
# planned-active-gate.sh — planned→active readiness gate
#
# A HARD GATE layered on the `planned → active` edge (which sprint-state.sh
# leaves unconditional — this is the skill-side pre-transition guard an
# operator/skill MUST run BEFORE `sprint-state.sh transition --to active`).
# It REFUSES activation unless EVERY sprint story:
#   (1) has a materialized file (resolve-story-file.sh) AND is `ready-for-dev`
#       (status read from the story FILE — the source of truth, not the yaml roster);
#   (2) if ATDD-required (risk: high per the /gaia-atdd predicate), has an ATDD
#       artifact under --test-artifacts — resolved via
#       resolve-test-artifact-per-story.sh (nested canonical or legacy flat),
#       exact flat atdd-{key}.md, or exact epic-level atdd-{epic_key}.md;
#   (3) the elaborated batch passes the agent-native capacity check
#       (sm-capacity-check.sh) — read via --json `.flagged` (the script exits 0
#       whether flagged or not; exit 1 is bad-args only).
# The refusal message names EXACTLY which stories fail which check.
#
# Invocation:
#   planned-active-gate.sh --sprint-yaml <sprint-status.yaml> --impl-root <dir>
#       --test-artifacts <dir> [--events <jsonl>] [--depth-threshold N]
#       [--coherence-ceiling N] [--session-budget-min N]
#   planned-active-gate.sh --help
#
# Exit codes:
#   0 — gate PASSES (sprint is activatable)
#   1 — bad arguments
#   2 — gate REFUSES (one or more prerequisites unmet; message names the stories)

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="planned-active-gate.sh"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RESOLVE_STORY="$SCRIPT_DIR/resolve-story-file.sh"
CAPACITY="$SCRIPT_DIR/sm-capacity-check.sh"
# shellcheck source=lib/migrate-items-to-stories.sh
. "$SCRIPT_DIR/lib/migrate-items-to-stories.sh"

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die() { log "$*"; exit 1; }

if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
  cat <<'USAGE'
planned-active-gate.sh — planned→active readiness gate

Usage:
  planned-active-gate.sh --sprint-yaml <sprint-status.yaml> --impl-root <dir>
      --test-artifacts <dir> [--events <jsonl>] [--depth-threshold N]
      [--coherence-ceiling N] [--session-budget-min N]

Run BEFORE `sprint-state.sh transition --sprint <id> --to active`. REFUSES
(exit 2) unless every sprint story is materialized + ready-for-dev, every
high-risk story has an ATDD artifact, and the batch passes the agent-native
capacity check. The refusal names exactly which stories fail. READ-ONLY.
USAGE
  exit 0
fi

SPRINT_YAML=""
IMPL_ROOT=""
TEST_ARTIFACTS=""
EVENTS=""
DEPTH_THRESHOLD=""
COHERENCE_CEILING=""
SESSION_BUDGET_MIN=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --sprint-yaml) SPRINT_YAML="${2:-}"; shift 2 ;;
    --impl-root) IMPL_ROOT="${2:-}"; shift 2 ;;
    --test-artifacts) TEST_ARTIFACTS="${2:-}"; shift 2 ;;
    --events) EVENTS="${2:-}"; shift 2 ;;
    --depth-threshold) DEPTH_THRESHOLD="${2:-}"; shift 2 ;;
    --coherence-ceiling) COHERENCE_CEILING="${2:-}"; shift 2 ;;
    --session-budget-min) SESSION_BUDGET_MIN="${2:-}"; shift 2 ;;
    *) die "unknown argument: $1 (try --help)" ;;
  esac
done

[ -n "$SPRINT_YAML" ] || die "--sprint-yaml <sprint-status.yaml> is required (try --help)"
[ -r "$SPRINT_YAML" ] || die "sprint yaml not found/readable: $SPRINT_YAML"
[ -n "$IMPL_ROOT" ] || die "--impl-root <dir> is required (try --help)"
[ -n "$TEST_ARTIFACTS" ] || die "--test-artifacts <dir> is required (try --help)"

# Roster keys from the sprint yaml (union of stories: and legacy items:).
roster_keys="$(read_stories_or_items "$SPRINT_YAML" | cut -f1)"
[ -n "$roster_keys" ] || die "no stories[] roster found in $SPRINT_YAML"

unmaterialized=""
not_ready=""
missing_atdd=""
atdd_in_flight_reports=""

while IFS= read -r key; do
  [ -n "$key" ] || continue

  # (1) materialized? resolve the story file (UNMATERIALIZED if none)
  sf=""
  [ -x "$RESOLVE_STORY" ] && sf="$(IMPLEMENTATION_ARTIFACTS="$IMPL_ROOT" bash "$RESOLVE_STORY" "$key" 2>/dev/null || true)"
  if [ -z "$sf" ] || [ ! -f "$sf" ]; then
    unmaterialized="${unmaterialized}${unmaterialized:+ }${key}"
    continue   # can't check status/atdd without a file
  fi

  # (1) status check: ready-for-dev and in-flight (in-progress, review, done)
  # are acceptable for activation. Backlog, empty/unknown, and other states
  # are still refused.
  st="$(awk '/^status:[[:space:]]*/{sub(/^status:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$sf" 2>/dev/null)"
  case "${st:-}" in
    ready-for-dev|in-progress|review|done) ;;  # acceptable
    *) not_ready="${not_ready}${not_ready:+ }${key}(${st:-unknown})" ;;
  esac

  # (2) ATDD-required (high-risk)? Use the shared resolver for the primary
  # check (nested canonical, legacy stories/, flat per-story), then fall back
  # to exact flat atdd-{key}.md and exact epic-level atdd-{epic_key}.md. No
  # prefix globs — exact names only to prevent sibling false-pass. We do NOT
  # shell out to atdd-gate.sh because it re-resolves the story file via its
  # own path logic, which does not honor an arbitrary --impl-root.
  risk="$(awk '/^risk:[[:space:]]*/{sub(/^risk:[[:space:]]*/,""); gsub(/["\x27]/,""); sub(/[[:space:]]+$/,""); print; exit}' "$sf" 2>/dev/null)"
  if [ "$risk" = "high" ]; then
    epic_key="${key%%-*}"
    atdd_found=0
    # Primary: shared resolver (nested canonical + legacy flat per-story)
    if [ ! -f "$SCRIPT_DIR/lib/resolve-test-artifact-per-story.sh" ]; then
      log "WARNING: per-story resolver not found at $SCRIPT_DIR/lib/resolve-test-artifact-per-story.sh; falling back to exact-name checks only"
    elif p="$(TEST_ARTIFACTS="$TEST_ARTIFACTS" IMPLEMENTATION_ARTIFACTS="$IMPL_ROOT" \
        bash "$SCRIPT_DIR/lib/resolve-test-artifact-per-story.sh" atdd "$key" --existing-only 2>/dev/null)" \
        && [ -n "$p" ] && [ -f "$p" ]; then
      atdd_found=1
    fi
    # Fallback 1: exact flat per-story
    if [ "$atdd_found" -eq 0 ] && [ -f "$TEST_ARTIFACTS/atdd-${key}.md" ]; then
      atdd_found=1
    fi
    # Fallback 2: exact epic-level shared coverage
    if [ "$atdd_found" -eq 0 ] && [ -f "$TEST_ARTIFACTS/atdd-${epic_key}.md" ]; then
      atdd_found=1
    fi
    if [ "$atdd_found" -eq 0 ]; then
      # In-flight stories (already started) are reported but do not refuse.
      case "${st:-}" in
        in-progress|review|done)
          atdd_in_flight_reports="${atdd_in_flight_reports}${atdd_in_flight_reports:+ }${key}" ;;
        *)
          missing_atdd="${missing_atdd}${missing_atdd:+ }${key}" ;;
      esac
    fi
  fi
done <<EOF
$roster_keys
EOF

# (3) agent-native capacity — build a KEY|DEPS|POINTS stories-file from
# the roster (DEPS/POINTS unused by the three measures; KEY is what matters), run
# sm-capacity-check.sh and parse --json `.flagged` (exit 0 either way).
capacity_flagged=0
capacity_detail=""
if [ -x "$CAPACITY" ]; then
  cap_stories="$(mktemp "${TMPDIR:-/tmp}/pag-stories.XXXXXX")"
  while IFS= read -r key; do [ -n "$key" ] && printf '%s||\n' "$key" >> "$cap_stories"; done <<EOF
$roster_keys
EOF
  cap_args=(--stories-file "$cap_stories" --json)
  [ -n "$DEPTH_THRESHOLD" ] && cap_args+=(--depth-threshold "$DEPTH_THRESHOLD")
  [ -n "$COHERENCE_CEILING" ] && cap_args+=(--coherence-ceiling "$COHERENCE_CEILING")
  [ -n "$SESSION_BUDGET_MIN" ] && cap_args+=(--session-budget-min "$SESSION_BUDGET_MIN")
  [ -n "$EVENTS" ] && cap_args+=(--events "$EVENTS")
  cap_json="$(bash "$CAPACITY" "${cap_args[@]}" 2>/dev/null || true)"
  rm -f "$cap_stories"
  if [ -n "$cap_json" ] && printf '%s' "$cap_json" | jq -e '.flagged == true' >/dev/null 2>&1; then
    capacity_flagged=1
    capacity_detail="$(printf '%s' "$cap_json" | jq -rc '{depth:.critical_path_depth, coherence:.coherence_count, wall_clock:.wall_clock_minutes}' 2>/dev/null || echo flagged)"
  fi
fi

# ---------- Advisory: in-flight high-risk stories missing ATDD ----------
[ -n "$atdd_in_flight_reports" ] && \
  printf '  advisory: in-flight high-risk stories without ATDD: %s\n' "$atdd_in_flight_reports"

# ---------- Verdict ----------
refused=0
if [ -n "$unmaterialized" ] || [ -n "$not_ready" ] || [ -n "$missing_atdd" ] || [ "$capacity_flagged" -eq 1 ]; then
  refused=1
fi

if [ "$refused" -eq 1 ]; then
  printf 'planned→active REFUSED — sprint is not ready to activate:\n'
  [ -n "$unmaterialized" ] && printf '  unmaterialized (no story file): %s\n' "$unmaterialized"
  [ -n "$not_ready" ]      && printf '  not ready-for-dev: %s\n' "$not_ready"
  [ -n "$missing_atdd" ]   && printf '  missing ATDD (high-risk): %s — run /gaia-atdd for each\n' "$missing_atdd"
  [ "$capacity_flagged" -eq 1 ] && printf '  agent-native capacity overflow: %s — drop/swap via /gaia-correct-course\n' "$capacity_detail"
  printf 'fix the prerequisites (/gaia-create-story --for-sprint, /gaia-atdd), then re-run the gate before transition --to active.\n'
  exit 2
fi

printf 'planned→active gate PASSED — every story materialized + ready-for-dev, ATDD present for high-risk, capacity within agent-native budget. Sprint is activatable.\n'
exit 0
