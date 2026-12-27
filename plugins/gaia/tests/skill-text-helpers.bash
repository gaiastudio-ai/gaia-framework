#!/usr/bin/env bash
# skill-text-helpers.bash: the text of a skill as an agent receives it.
#
# Before Claude Code hands a SKILL.md to an agent it replaces the argument
# placeholders in the text, in code blocks too:
#   $ARGUMENTS       all arguments as typed
#   $ARGUMENTS[N]    argument N, counted from 0
#   $N               the same; not when a letter, digit or _ follows the number
# A placeholder without a matching argument stays as it is. A single backslash
# directly before a placeholder keeps it and is dropped itself. When no
# placeholder got a value, "ARGUMENTS: <all arguments>" is added at the end.
# See https://code.claude.com/docs/en/skills.

# skill_as_received <SKILL.md> [argument...]: print the text after the frontmatter
# with the arguments filled in.
skill_as_received() {
  local file="$1"
  shift
  [ -f "$file" ] || { printf 'skill_as_received: no file %s\n' "$file" >&2; return 1; }
  SKILL_ARGS="$*" SKILL_ARG_LINES="$(if [ "$#" -gt 0 ]; then printf '%s\n' "$@"; fi)" awk '
    # A backslash escapes only when it is the only one directly before the token.
    function escaped(s, at) {
      return at > 1 && substr(s, at - 1, 1) == "\\" && !(at > 2 && substr(s, at - 2, 1) == "\\")
    }
    function fill(s,   out, tok, n, value, known) {
      out = ""
      while (match(s, /\$(ARGUMENTS(\[[0-9]+\])?|[0-9]+)/)) {
        tok = substr(s, RSTART, RLENGTH)
        known = 0
        if (tok == "$ARGUMENTS") {
          value = all; known = (all != "")
        } else if (tok ~ /^\$[0-9]/ && substr(s, RSTART + RLENGTH, 1) ~ /[A-Za-z0-9_]/) {
          known = 0
        } else {
          n = tok; gsub(/[^0-9]/, "", n); n += 0
          if (n < count) { value = arg[n]; known = 1 }
        }
        if (escaped(s, RSTART)) {
          out = out substr(s, 1, RSTART - 2) tok
        } else if (known) {
          out = out substr(s, 1, RSTART - 1) value; used = 1
        } else {
          out = out substr(s, 1, RSTART - 1) tok
        }
        s = substr(s, RSTART + RLENGTH)
      }
      return out s
    }
    BEGIN {
      all = ENVIRON["SKILL_ARGS"]
      count = 0
      if (all != "") { count = split(ENVIRON["SKILL_ARG_LINES"], a, "\n"); for (i = 1; i <= count; i++) arg[i - 1] = a[i] }
    }
    NR == 1 && /^---$/ { front = 1; next }
    front { if ($0 == "---") front = 0; next }
    { print fill($0) }
    END { if (all != "" && !used) printf "\n\nARGUMENTS: %s", all }
  ' "$file"
}

# skill_dollar_digits <skills dir>: print "file:line: text" for every dollar
# sign directly followed by a digit in a SKILL.md, unless a single backslash
# escapes it. Status 0: none found, 1: found, 2: no SKILL.md could be read.
skill_dollar_digits() {
  local dir="$1" list
  list="$(find "$dir" -type f -name SKILL.md | LC_ALL=C sort)" || return 2
  [ -n "$list" ] || { printf 'no SKILL.md under %s\n' "$dir" >&2; return 2; }
  local f found=0 out
  while IFS= read -r f; do
    out="$(awk -v name="${f#"$dir"/}" '
      {
        s = $0; at = 0
        while (match(s, /\$[0-9]/)) {
          at += RSTART
          if (!(at > 1 && substr($0, at - 1, 1) == "\\" && !(at > 2 && substr($0, at - 2, 1) == "\\"))) {
            printf "%s:%d: %s\n", name, FNR, $0
            break
          }
          s = substr($0, at + 1)
        }
      }' "$f")" || return 2
    [ -z "$out" ] || { printf '%s\n' "$out"; found=1; }
  done <<<"$list"
  return "$found"
}
