#!/usr/bin/env bash
# commit-msg.sh — gaia-dev-story Step 10 commit-message helper
#
# Reads a story file's YAML frontmatter (key, title, type) and emits a
# Conventional Commit message on stdout. The output is safe to feed to
# `git commit -F -`.
#
# Usage:
#   commit-msg.sh <story_path> [--scope <product_scope>]
#
# Output (subject line + blank line + Story: body line):
#   <type>[(<scope>)]: <title>
#
#   Story: <story_key>
#
# A title that does not start with a lowercase letter gets a verb in front
# (`feat: wire Login page`).
#
# The subject is at most 72 bytes. A longer one is shortened at the end of the
# last whole word that fits, or inside the first title word when that word
# alone is too long, but never inside a UTF-8 character. The type, the scope,
# the verb and some title text are always kept. A shortened subject carries no
# marker: nothing in it shows that text is missing.
#
# Type mapping (from frontmatter `type:` field):
#   feature  -> feat
#   bug      -> fix
#   refactor -> refactor
#   chore    -> chore
#   missing or unrecognized -> feat (default)
#
# The --scope flag adds a product scope (e.g., sprint-state, pr-create) to the
# subject. The scope must be lowercase alphanumeric + hyphens, and must not
# look like a story key. When omitted, the subject is scopeless.
#
# Hard rules (per CLAUDE.md):
#   - The shell-builtin string-execution primitive is banned outright.
#     Frontmatter is parsed via awk; values flow through `printf '%s'` —
#     never echo, never command substitution into shell.
#   - No `Claude`, `AI`, or `Co-Authored-By` strings emitted.
#
# Exit codes:
#   0 — success; message printed on stdout.
#   1 — usage error / missing file / invalid scope, or a scope
#       so long that no title text fits in the subject.
#   2 — malformed frontmatter / missing required field (key or title).

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="gaia-dev-story/commit-msg.sh"

log() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; }
die_usage() { log "$*"; exit 1; }
die_parse() { log "$*"; exit 2; }

# --- Arg validation -------------------------------------------------------

if [ $# -lt 1 ]; then
  die_usage "usage: commit-msg.sh <story_path> [--scope <product_scope>]"
fi

STORY_PATH_INPUT="$1"
shift

# Parse optional --scope flag
SCOPE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --scope)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        die_usage "--scope requires a non-empty value"
      fi
      SCOPE="$2"
      shift 2
      ;;
    *)
      die_usage "unknown option: $1"
      ;;
  esac
done

# Validate scope when provided
if [ -n "$SCOPE" ]; then
  # Must be lowercase alphanumeric + hyphens, starting with alnum.
  scope_re='^[a-z0-9][a-z0-9-]*$'
  if ! [[ "$SCOPE" =~ $scope_re ]]; then
    die_usage "scope must be lowercase alphanumeric + hyphens (e.g., --scope design-review): $SCOPE"
  fi
  # Must not look like a story key (case-insensitive on the S separator).
  key_shape_re='^[A-Za-z]+[0-9]+-[Ss][0-9]+$'
  if [[ "$SCOPE" =~ $key_shape_re ]]; then
    die_usage "scope must not look like a story key (e.g., --scope design-review): $SCOPE"
  fi
fi

# Path-traversal rejection (defense in depth)
case "$STORY_PATH_INPUT" in
  *..*) die_usage "path traversal rejected: $STORY_PATH_INPUT" ;;
esac

if [ ! -f "$STORY_PATH_INPUT" ]; then
  die_usage "story file not found: $STORY_PATH_INPUT"
fi

# --- Frontmatter extraction (shared via frontmatter-lib.sh) --

SCRIPT_DIR_FOR_LIB="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=./frontmatter-lib.sh
# shellcheck disable=SC1091
. "$SCRIPT_DIR_FOR_LIB/frontmatter-lib.sh"

FRONTMATTER="$(fm_slice "$STORY_PATH_INPUT")" || die_parse "malformed frontmatter (unbalanced '---' markers): $STORY_PATH_INPUT"

get_field() {
  local key="$1"
  printf '%s\n' "$FRONTMATTER" | fm_get_field "$key"
}

# Tolerate the `story_key:` convention every other story-consuming skill
# accepts; canonical `key:` takes precedence.
get_field_aliased() {
  local canonical="$1" alias="$2" val
  val="$(get_field "$canonical")"
  if [ -z "$val" ]; then
    val="$(get_field "$alias")"
  fi
  printf '%s' "$val"
}

STORY_KEY_VAL="$(get_field_aliased key story_key)"
TITLE_VAL="$(get_field title)"
TYPE_VAL="$(get_field type)"

if [ -z "$STORY_KEY_VAL" ]; then
  die_parse "missing required frontmatter field: key (or alias story_key)"
fi
if [ -z "$TITLE_VAL" ]; then
  die_parse "missing required frontmatter field: title"
fi

# --- Type mapping ---------------------------------------------------------
#
# PREFIX is the Conventional-Commit `<type>` token; VERB is the lowercase
# leading word prepended to the subject body so commitlint's subject-case
# rule (which rejects start-case / pascal-case / upper-case) accepts ALL-CAPS
# story titles like "SKILL.md gate wiring" without manual `gh pr edit`
# intervention.

case "$TYPE_VAL" in
  feature)  PREFIX="feat";     VERB="wire" ;;
  bug)      PREFIX="fix";      VERB="fix" ;;
  refactor) PREFIX="refactor"; VERB="refactor" ;;
  chore)    PREFIX="chore";    VERB="update" ;;
  *)        PREFIX="feat";     VERB="wire" ;;  # default for unrecognized or missing
esac

# --- Title sanitization ---------------------------------------------------
#
# Newlines must not break the single-line subject contract. Carriage returns
# get the same treatment for safety against CRLF input.
TITLE_ONELINE="$(printf '%s' "$TITLE_VAL" | tr '\r\n' '  ')"

# --- Strip the story's own key from the title -----------------------------
#
# When the story title contains its own key (e.g., "<KEY>: fix the thing"
# or "Fix (<KEY>) thing" or "Fix [<KEY>] regression" or "Fix <KEY>, thing"),
# strip it so the subject is clean. The match is case-insensitive so that
# "k1-s1", "K1-S1" and "K1-s1" are all recognised as the story's own key.
# A different story's key is never stripped (only the own key is targeted).
#
# Bracket/paren pairs are consumed only when the key fills them:
#   "Fix (K1-S1) thing" → "Fix thing"       (key fills the parens)
#   "Fix (K1-S1 thing)" → "Fix (thing)"     (key does NOT fill — leave parens)
#
# A leading colon is always consumed with the key — "a:<KEY>" strips the
# colon and key, keeping "a"; "Fix:<KEY>" → "Fix".
#
# Over-strip guard: a longer key (e.g., K1-S10) must survive when stripping
# K1-S1. The function checks the character immediately after the key — if it
# is alphanumeric, the match is part of a longer token and is left alone.
_strip_key_from_title() {
  local s="$1" key="$2"
  local klen=${#key}
  local changed=1

  # Case-insensitive comparison via nocasematch (bash 3.2+). Save and
  # restore the previous setting so the caller is unaffected.
  local _prev_nocasematch=""
  if shopt -q nocasematch 2>/dev/null; then _prev_nocasematch=1; fi
  shopt -s nocasematch

  while [ "$changed" -eq 1 ]; do
    changed=0
    local i=0 slen=${#s}

    while [ "$i" -lt "$slen" ]; do
      # Extract the candidate substring and compare case-insensitively
      # (nocasematch makes == ignore case).
      local candidate="${s:$i:$klen}"
      if [[ "$candidate" != "$key" ]]; then
        i=$((i + 1)); continue
      fi

      # Candidate match at position $i. Check boundaries.
      # Left boundary: start of string, or non-alnum char before.
      if [ "$i" -gt 0 ]; then
        local lc="${s:$((i - 1)):1}"
        case "$lc" in
          [A-Za-z0-9]) i=$((i + 1)); continue ;;
        esac
      fi
      # Right boundary: end of string, or non-alnum char after.
      local after_pos=$((i + klen))
      if [ "$after_pos" -lt "$slen" ]; then
        local rc="${s:$after_pos:1}"
        case "$rc" in
          [A-Za-z0-9]) i=$((i + 1)); continue ;;
        esac
      fi

      # Valid boundary match. Compute the strip range.
      local left="$i" right="$after_pos"

      # Consume a bracket/paren pair ONLY when the key fills it — i.e.,
      # there is a matching closer immediately after the key.
      if [ "$left" -gt 0 ] && [ "$right" -lt "$slen" ]; then
        local lp="${s:$((left - 1)):1}"
        local rp="${s:$right:1}"
        if { [ "$lp" = "(" ] && [ "$rp" = ")" ]; } ||
           { [ "$lp" = "[" ] && [ "$rp" = "]" ]; }; then
          left=$((left - 1))
          right=$((right + 1))
        fi
      fi

      # Consume a leading colon. The colon acts as a separator between the
      # preceding word and the key — removing the key also removes the colon
      # so "Fix:KEY" → "Fix" and "a:KEY thing" → "a thing".
      if [ "$left" -gt 0 ]; then
        local lp2="${s:$((left - 1)):1}"
        if [ "$lp2" = ":" ]; then
          left=$((left - 1))
        fi
      fi

      # Consume trailing colon, comma, or dot (not bracket/paren —
      # those are handled above as paired delimiters only).
      if [ "$right" -lt "$slen" ]; then
        local tc="${s:$right:1}"
        case "$tc" in
          ":"|","|".") right=$((right + 1)) ;;
        esac
      fi

      # Consume whitespace on both sides of the gap.
      while [ "$right" -lt "$slen" ] && [ "${s:$right:1}" = " " ]; do
        right=$((right + 1))
      done
      while [ "$left" -gt 0 ] && [ "${s:$((left - 1)):1}" = " " ]; do
        left=$((left - 1))
      done

      # Splice: keep a single space between before and after when both exist,
      # unless the seam sits inside a bracket pair (before ends with "(" or
      # "[", or after starts with ")" or "]") — then join directly so we
      # don't inject a space into "(thing)" or "[thing]".
      local before="${s:0:$left}" after="${s:$right}"
      if [ -n "$before" ] && [ -n "$after" ]; then
        local last_before="${before: -1}"
        local first_after="${after:0:1}"
        case "$last_before" in
          "(" | "[") s="${before}${after}" ;;
          *)
            case "$first_after" in
              ")" | "]") s="${before}${after}" ;;
              *) s="${before} ${after}" ;;
            esac ;;
        esac
      else
        s="${before}${after}"
      fi
      changed=1; break
    done
  done

  # Collapse any doubled spaces left by stripping.
  while true; do
    case "$s" in
      *"  "*) s="${s%%  *} ${s#*  }" ;;
      *) break ;;
    esac
  done

  # Restore nocasematch to its previous state.
  if [ -z "$_prev_nocasematch" ]; then shopt -u nocasematch 2>/dev/null; fi

  printf '%s' "$s"
}

TITLE_ONELINE="$(_strip_key_from_title "$TITLE_ONELINE" "$STORY_KEY_VAL")"

# Trim leading/trailing whitespace after stripping.
TITLE_ONELINE="$(printf '%s' "$TITLE_ONELINE" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"

# If the title is now empty (it was nothing but the key), refuse.
if [ -z "$TITLE_ONELINE" ]; then
  die_parse "title is empty after stripping the story key — provide a meaningful title"
fi

# --- Subject prefix: type, scope, and a lowercase verb when needed --------
#
# Skip the verb when the title already starts with a lowercase ASCII letter
# (so re-running on `wire X` does not produce `wire wire X`). Otherwise
# always put `<VERB> ` in front so the first character after the type is
# lowercase — that is what commitlint's `subject-case` rule cares about.
#
# Detection: `[[ "$TITLE_ONELINE" =~ ^[a-z] ]]` — strict ASCII lower-case
# regex. Anything else (uppercase, digit, symbol) gets the verb.
SUBJECT_PREFIX="$PREFIX"
if [ -n "$SCOPE" ]; then
  SUBJECT_PREFIX="${SUBJECT_PREFIX}(${SCOPE})"
fi
SUBJECT_PREFIX="${SUBJECT_PREFIX}: "
if ! [[ "$TITLE_ONELINE" =~ ^[a-z] ]]; then
  SUBJECT_PREFIX="${SUBJECT_PREFIX}${VERB} "
fi

# --- 72-byte cap ----------------------------------------------------------
#
# LC_ALL=C is set, so lengths and offsets below are bytes. Only the title is
# ever shortened; the prefix stays whole.

# Print the text without trailing whitespace and dangling separators.
_trim_cut_end() {
  local s="$1"
  while :; do
    case "$s" in
      *" "|*","|*";"|*":"|*"-") s="${s%?}" ;;
      *) break ;;
    esac
  done
  printf '%s' "$s"
}

# Print the title shortened to at most <room> bytes (nothing when no
# character fits). The title must be longer than <room>.
_shorten_title() {
  local title="$1" room="$2" cut whole back=0
  cut="${title:0:$room}"

  # Prefer whole words: drop the partial word at the end, if there is one.
  whole="$cut"
  if [ "${title:$room:1}" != " " ]; then
    case "$cut" in
      *" "*) whole="${cut% *}" ;;
      *) whole="" ;;
    esac
  fi
  whole="$(_trim_cut_end "$whole")"
  case "$whole" in
    # At least one letter, digit or non-ASCII character: a word is left.
    *[A-Za-z0-9]*|*[$'\x80'-$'\xff']*) printf '%s' "$whole"; return 0 ;;
  esac

  # The first word alone does not fit: cut inside it. When the first byte left
  # out continues a UTF-8 character, back up to where that character starts (at
  # most 3 bytes; more means the title is not UTF-8, and the cut stays).
  while [ "$back" -lt 4 ] && [ "$back" -lt "$room" ]; do
    case "${title:$((room - back)):1}" in
      [$'\x80'-$'\xbf']) back=$((back + 1)) ;;
      *) break ;;
    esac
  done
  if [ "$back" -lt 4 ]; then
    cut="${title:0:$((room - back))}"
  fi
  whole="$(_trim_cut_end "$cut")"
  # A title made of separators only keeps them.
  printf '%s' "${whole:-$cut}"
}

if [ "$((${#SUBJECT_PREFIX} + ${#TITLE_ONELINE}))" -gt 72 ]; then
  TITLE_ROOM=$((72 - ${#SUBJECT_PREFIX}))
  if [ "$TITLE_ROOM" -gt 0 ]; then
    TITLE_ONELINE="$(_shorten_title "$TITLE_ONELINE" "$TITLE_ROOM")"
  else
    TITLE_ONELINE=""
  fi
  if [ -z "$TITLE_ONELINE" ]; then
    die_usage "scope leaves no room for the title in a 72-byte subject: $SCOPE"
  fi
fi
SUBJECT="${SUBJECT_PREFIX}${TITLE_ONELINE}"

# --- Emit ----------------------------------------------------------------
#
# Subject line + blank line + Story: body line.
printf '%s\n\nStory: %s\n' "$SUBJECT" "$STORY_KEY_VAL"

exit 0
