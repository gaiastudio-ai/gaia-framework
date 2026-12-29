#!/usr/bin/env bash
# ac-coverage-analyzer.sh — deterministic AC-to-test coverage analyzer.
#
# Analyses a story's acceptance criteria against discovered test files and
# produces a single JSON check object (name: "ac-coverage") suitable for
# inclusion in analysis-results.json.
#
# Usage:
#   ac-coverage-analyzer.sh --story-file <path> --story-key <key> \
#     [--test-dir <dir>] [--stack <stack>]...
#   ac-coverage-analyzer.sh --story-file <path> --story-key <key> \
#     [--stack <stack>]... --print-stacks
#
# --stack may be repeated; distinct values in the given order. With one
# distinct stack, stdout/stderr/exit are byte-identical to the single-stack
# form. With several, the check carries a "stacks" array.
#
# --print-stacks prints the stacks of the story's map and File List files,
# one argument per line (--stack/value and --undecided/path pairs), and
# exits. It needs no --test-dir and runs no discovery.
#
# A test counts for the story when the story key is in its path or name, or
# when test-ac-map.json lists it. That file is read only from the story folder
# (the directory of a --story-file named story.md):
#   {"entries": [{"ac": "AC1", "file": "<repository-relative path>",
#                 "test": "<test name>"}]}
# An entry may also have a "ref": a full commit of the integration branch. Its
# file is then read at that commit, not in --test-dir, and it counts only with
# a matching run in guard-runs.json, written by record-guard-run.sh.
# An entry may instead name recorded evidence, {"ac": "AC1", "evidence": "ev-1"},
# an entry of ac-evidence.json in the story folder, written by
# record-ac-evidence.sh: a reproduction record or a CI job run. It counts only
# when the record holds, is bound to the reviewed commit, and the criterion's
# text names that kind of check.
#
# Exit codes:
#   0 — success (JSON check on stdout; or --print-stacks output on stdout)
#   1 — missing required argument or unrecoverable error (unknown stack,
#       any test-discovery failure, including a timeout, a test file that
#       cannot be read or holds a NUL byte, an incomplete list of test names,
#       or a broken map; or --print-stacks: unreadable story, broken map,
#       unknown passed stack)

set -euo pipefail
LC_ALL=C
export LC_ALL

_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ---------------------------------------------------------------------------
# Known stacks
# ---------------------------------------------------------------------------

_KNOWN_STACKS="ts-dev java-dev python-dev go-dev flutter-dev mobile-dev angular-dev bash-dev embedded-dev"

_is_known_stack() {
  local _s
  for _s in $_KNOWN_STACKS; do
    [ "$_s" = "$1" ] && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

STORY_FILE=""
STORY_KEY=""
TEST_DIR="."
# Newline-separated list of distinct stacks, in the order given.
_STACKS=""
_STACKS_COUNT=0
_STACK_SEEN=" "
_STACK_DEFAULTED=1
_PRINT_STACKS=0
# First bad --stack value (kept verbatim, never split).
_BAD_STACK=""
_HAS_BAD_STACK=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --story-file)
      [ "$#" -ge 2 ] || { printf 'ac-coverage-analyzer.sh: --story-file requires a path\n' >&2; exit 1; }
      STORY_FILE="$2"; shift 2 ;;
    --story-key)
      [ "$#" -ge 2 ] || { printf 'ac-coverage-analyzer.sh: --story-key requires a value\n' >&2; exit 1; }
      STORY_KEY="$2"; shift 2 ;;
    --test-dir)
      [ "$#" -ge 2 ] || { printf 'ac-coverage-analyzer.sh: --test-dir requires a path\n' >&2; exit 1; }
      TEST_DIR="$2"; shift 2 ;;
    --stack)
      [ "$#" -ge 2 ] || { printf 'ac-coverage-analyzer.sh: --stack requires a value\n' >&2; exit 1; }
      _STACK_DEFAULTED=0
      # Validate: must be one of the nine known names (no empty, no spaces, no newlines).
      if [ "$_HAS_BAD_STACK" -eq 0 ] && ! _is_known_stack "$2"; then
        _BAD_STACK="$2"
        _HAS_BAD_STACK=1
      fi
      # Dedup: add only if not already seen and not the bad value.
      if [ "$_HAS_BAD_STACK" -eq 0 ]; then
        case "$_STACK_SEEN" in
          *" $2 "*) ;;  # already seen — skip
          *)
            _STACK_SEEN="$_STACK_SEEN$2 "
            if [ "$_STACKS_COUNT" -eq 0 ]; then
              _STACKS="$2"
            else
              _STACKS="$_STACKS
$2"
            fi
            _STACKS_COUNT=$((_STACKS_COUNT + 1))
            ;;
        esac
      fi
      shift 2 ;;
    --print-stacks)
      _PRINT_STACKS=1; shift ;;
    *)
      printf 'ac-coverage-analyzer.sh: unknown argument: %s\n' "$1" >&2; exit 1 ;;
  esac
done

[ -n "$STORY_FILE" ] || { printf 'ac-coverage-analyzer.sh: missing required --story-file\n' >&2; exit 1; }
[ -n "$STORY_KEY" ]  || { printf 'ac-coverage-analyzer.sh: missing required --story-key\n' >&2; exit 1; }

# Apply default stack when none given (not in --print-stacks mode).
if [ "$_STACK_DEFAULTED" -eq 1 ] && [ "$_PRINT_STACKS" -eq 0 ]; then
  _STACKS="ts-dev"
  _STACKS_COUNT=1
fi

# Bad-stack display text (newlines shown as blanks), built once.
_BAD_DISPLAY=""
if [ "$_HAS_BAD_STACK" -eq 1 ]; then
  _BAD_DISPLAY="$(printf '%s' "$_BAD_STACK" | tr '\n' ' ')"
fi

# ---------------------------------------------------------------------------
# Single work directory — cleaned by one EXIT trap
# ---------------------------------------------------------------------------

_TMPDIR="${TMPDIR:-/tmp}"
_WORKDIR="$(mktemp -d "$_TMPDIR/ac-cov-XXXXXX")"
trap 'rm -rf "$_WORKDIR"' EXIT

_AC_LIST="$_WORKDIR/aclist"
_TEST_PAIRS="$_WORKDIR/testpairs"
_PAIRS_RAW="$_WORKDIR/test-pairs-raw"
_TEST_COPIES="$_WORKDIR/test-copies"
_TEST_COPY="$_TEST_COPIES/1"
_NULS="$_WORKDIR/nuls"
_NAMES="$_WORKDIR/names"
_FINDINGS="$_WORKDIR/findings"
_AC_RESULTS="$_WORKDIR/acresults"
_NDJSON_AC="$_WORKDIR/ndjson-ac"
_NDJSON_FINDINGS="$_WORKDIR/ndjson-find"
_NDJSON_UNATTR="$_WORKDIR/ndjson-unattr"
_PATTERNS="$_WORKDIR/patterns"
_MATCH_OUT="$_WORKDIR/matchout"
_FIND_ERR="$_WORKDIR/find-stderr"
_MAP_JSON="$_WORKDIR/map.json"
_MAP_CHECK="$_WORKDIR/map-check.json"
_MAP_PAIRS="$_WORKDIR/map-pairs"
_REF_ENTRIES="$_WORKDIR/ref-entries.json"
_REF_COVERED="$_WORKDIR/ref-covered.json"
_REF_PAIRS="$_WORKDIR/ref-pairs"

# ---------------------------------------------------------------------------
# Test-to-AC map of the story folder
#
# Only a story.md has a folder of its own; a story file with another name lies
# in a directory shared with other stories, so it has no map. A map that is
# there but cannot be used fails the analyzer: it must never look like no map.
# The file name and the problem come first in the message, because the
# collector shortens it.
# ---------------------------------------------------------------------------

_map_fail() {
  printf 'ac-coverage-analyzer.sh: test-ac-map.json in the story folder %s (exit 1)\n' "$1" >&2
  exit 1
}

_HAS_MAP=0
_map_file=""
case "$STORY_FILE" in
  story.md)   _map_file="./test-ac-map.json" ;;
  */story.md) _map_file="${STORY_FILE%/*}/test-ac-map.json" ;;
esac
# -L as well: a dangling link is a broken map, not a missing one.
if [ -n "$_map_file" ] && { [ -e "$_map_file" ] || [ -L "$_map_file" ]; }; then
  _HAS_MAP=1
  cat < "$_map_file" > "$_MAP_JSON" 2>/dev/null || _map_fail "cannot be read"
  jq -s '.' "$_MAP_JSON" > /dev/null 2>&1 || _map_fail "is not valid JSON"
  _map_problem="$(jq -r -s '
    if length != 1 or (.[0] | type) != "object" then "must hold one JSON object"
    elif (.[0].entries | type) != "array" then "has no entries array"
    else
      first(
        .[0].entries | to_entries[] | (.key + 1 | tostring) as $n | .value
        | if type != "object" then "entry \($n) is not an object"
          elif has("evidence") then . as $e
            | if any(("file", "test", "ref"); . as $f | $e | has($f))
                then "entry \($n) names evidence and a file, test or ref"
              else ("ac", "evidence") as $f
                | select(($e[$f] | type) != "string" or $e[$f] == "")
                | "entry \($n) has no \($f)"
              end
          else . as $e | ("ac", "file", "test") as $f
            | select(($e[$f] | type) != "string" or $e[$f] == "")
            | "entry \($n) has no \($f)"
          end
      ) // ""
    end' "$_MAP_JSON")" || _map_fail "could not be checked"
  case "$_map_problem" in
    "") ;;
    entry*) _map_fail "is broken: $_map_problem" ;;
    *) _map_fail "$_map_problem" ;;
  esac
fi

# ---------------------------------------------------------------------------
# _is_test_path <path> <stack> — the discovery patterns of _find_tests, for a
# path relative to the repository root. Stack is required.
# ---------------------------------------------------------------------------

_is_test_path() {
  local path="/$1" name="${1##*/}" _itp_stack="$2"
  case "$_itp_stack" in
    ts-dev)
      case "$name" in
        *.test.ts|*.test.tsx|*.test.js|*.test.jsx) return 0 ;;
        *.spec.ts|*.spec.tsx|*.spec.js|*.spec.jsx) return 0 ;;
      esac
      case "$path" in
        */__tests__/*.ts|*/__tests__/*.tsx|*/__tests__/*.js|*/__tests__/*.jsx) return 0 ;;
      esac ;;
    java-dev) case "$path" in */src/test/*Test.java) return 0 ;; esac ;;
    python-dev) case "$name" in test_*.py|*_test.py) return 0 ;; esac ;;
    go-dev) case "$name" in *_test.go) return 0 ;; esac ;;
    flutter-dev) case "$path" in */test/*_test.dart) return 0 ;; esac ;;
    mobile-dev) case "$name" in *Tests.swift|*Test.kt) return 0 ;; esac ;;
    angular-dev) case "$name" in *.spec.ts|*.spec.js|*.test.ts|*.test.js) return 0 ;; esac ;;
    bash-dev) case "$name" in *.bats) return 0 ;; esac ;;
    embedded-dev) case "$name" in *_test.c|*_test.cpp) return 0 ;; esac ;;
  esac
  return 1
}

# ---------------------------------------------------------------------------
# --print-stacks mode: print the stacks of the story's map and File List
# files, then exit. Runs before any discovery; needs no --test-dir.
# ---------------------------------------------------------------------------

if [ "$_PRINT_STACKS" -eq 1 ]; then
  # Refuse an unknown passed stack.
  if [ "$_HAS_BAD_STACK" -eq 1 ]; then
    printf 'ac-coverage-analyzer.sh: unknown stack: %s (exit 1)\n' "$_BAD_DISPLAY" >&2
    exit 1
  fi
  # Refuse an unreadable story.
  if [ ! -r "$STORY_FILE" ]; then
    printf 'ac-coverage-analyzer.sh: story file not readable: %s (exit 1)\n' "$STORY_FILE" >&2
    exit 1
  fi

  # Classify a file path: print its stack or nothing. Try passed stacks first,
  # then the fixed list (ts-dev before angular-dev). Uses the shared
  # _is_test_path defined above (one table only).
  _ps_stack_of() {
    local _pp="$1" _ps
    # Passed stacks first.
    if [ "$_STACKS_COUNT" -gt 0 ]; then
      while IFS= read -r _ps; do
        [ -n "$_ps" ] || continue
        _is_test_path "$_pp" "$_ps" && { printf '%s' "$_ps"; return 0; }
      done <<EOF
$_STACKS
EOF
    fi
    # Fixed list.
    local _fs
    for _fs in $_KNOWN_STACKS; do
      _is_test_path "$_pp" "$_fs" && { printf '%s' "$_fs"; return 0; }
    done
    return 1
  }

  # Is a File List candidate test-looking? Map files are always undecided
  # (checked by the caller); this function is only for File List entries.
  # Better one name too many in the report than a test lost without notice.
  _ps_looks_like_test() {
    local _pn="${1##*/}" _pnl _pdir
    _pnl="$(printf '%s' "$_pn" | tr '[:upper:]' '[:lower:]')"
    # A bare word without a dot AND without a slash is never a file path.
    case "$1" in *.*|*/*) ;; *) return 1 ;; esac
    # A name whose basename has no dot is a directory or a word, not a file.
    case "$_pn" in *.*) ;; *) return 1 ;; esac
    # 1. Data and document endings never.
    case "$_pnl" in
      *.md|*.json|*.yaml|*.yml|*.txt|*.html|*.csv|*.tsv|*.xml|*.snap|*.bash|\
*.lock|*.log|*.toml|*.ini|*.cfg|*.css|*.scss|*.svg|*.png|*.jpg|*.gif|*.pdf) return 1 ;;
    esac
    # 2. Stem (basename without its last .extension) ends in a test word:
    #    test, tests, spec, e2e bounded by start, ., _, -; CamelCase
    #    Test, Tests, Spec, IT. Also matches with "helper" in the name
    #    (e.g. app.e2e-spec.ts, foo-test.js).
    local _stem="${_pnl%.*}"
    case "$_stem" in
      test|*[._-]test) return 0 ;; tests|*[._-]tests) return 0 ;;
      spec|*[._-]spec) return 0 ;; e2e|*[._-]e2e) return 0 ;;
    esac
    local _stemO="${_pn%.*}"
    case "$_stemO" in
      *Test|*Tests|*Spec|*IT) return 0 ;;
    esac
    # 3. "helper" in the name -> no.
    case "$_pnl" in *helper*) return 1 ;; esac
    # 4. A test word at any other place with bounds start, ., _, -;
    #    Test + capital at the start (TestOrder.java); .cy.
    case "$_pnl" in
      test[._-]*|*[._-]test[._-]*) return 0 ;;
      tests[._-]*|*[._-]tests[._-]*) return 0 ;;
      spec[._-]*|*[._-]spec[._-]*) return 0 ;;
      e2e[._-]*|*[._-]e2e[._-]*) return 0 ;;
    esac
    case "$_pn" in Test[A-Z]*) return 0 ;; esac
    case "$_pnl" in *.cy.*) return 0 ;; esac
    # 5. A file with an ending below test, tests, spec, __tests__ or e2e.
    _pdir="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "/$_pdir" in
      */test/*|*/tests/*|*/spec/*|*/__tests__/*|*/e2e/*) return 0 ;;
    esac
    return 1
  }

  # Collect file paths from map entries (file field, plain and ref, not evidence).
  _ps_files="$_WORKDIR/ps-files"
  : > "$_ps_files"
  if [ "$_HAS_MAP" -eq 1 ]; then
    jq -r '.entries[] | select(has("evidence") | not) | .file' "$_MAP_JSON" >> "$_ps_files"
  fi

  # Read File List section from the story.
  # Section rules (same as _bats_mentions in qa-test-runner.sh):
  #   - up to three blanks before a heading
  #   - only a heading without leading blanks ends the section
  #   - a sub-heading stays in the section AND its text is read for paths
  #   - a # line inside a fence does not count as a heading
  # For each candidate: strip bold * at both ends, :digits, #Ldigits,
  # trailing . , : ;. Text before, between, and after backticked spans is
  # processed; an unclosed backtick is treated as outside text. Inside a
  # span blanks split parts; parts are tagged "s" (stack-only, never
  # undecided). ts-dev and angular-dev overlap and read names alike.
  _ps_fl="$_WORKDIR/ps-fl"
  LC_ALL=C awk '
    function clean(p,    prev) {
      # Repeat until nothing changes: *, _ and ~~ at both ends (never one
      # side only: __tests__/a.ts stays), :12, :12-20, :12:3, #L10,
      # #L10-L20, trailing . , : ;.
      do {
        prev = p
        while (length(p) >= 2 && substr(p, 1, 1) == "*" && substr(p, length(p), 1) == "*")
          p = substr(p, 2, length(p) - 2)
        while (length(p) >= 2 && substr(p, 1, 1) == "_" && substr(p, length(p), 1) == "_")
          p = substr(p, 2, length(p) - 2)
        if (length(p) >= 4 && substr(p, 1, 2) == "~~" && substr(p, length(p) - 1, 2) == "~~")
          p = substr(p, 3, length(p) - 4)
        sub(/:[0-9]+([-:][0-9]+)*$/, "", p)
        sub(/#L[0-9]+(-L[0-9]+)?$/, "", p)
        sub(/[.,:;]+$/, "", p)
      } while (p != prev)
      if (p == "" || p == "-" || p == "+") return ""
      if (p ~ /^[0-9]+[.)]$/) return ""
      if (p ~ /^\[[ xX]\]$/) return ""
      if (p ~ /^[*_~]+$/) return ""
      sub(/^\[/, "", p); sub(/\]$/, "", p)
      if (p == "") return ""
      return p
    }
    # expand_brace: a{x,y} -> print each expansion. The br array is a
    # local parameter so nested calls do not clobber each other.
    function expand_brace(p,    i,pre,tail,j,opt,k,start,br) {
      i = index(p, "{")
      if (i == 0) { print p; return }
      pre = substr(p, 1, i - 1)
      tail = substr(p, i + 1)
      j = index(tail, "}")
      if (j == 0) { print p; return }
      opt = substr(tail, 1, j - 1)
      tail = substr(tail, j + 1)
      k = split(opt, br, ",")
      for (start = 1; start <= k; start++)
        expand_brace(pre br[start] tail)
    }
    # protect_brace_commas: replace commas inside matched {...} with \x01
    # so the comma separator does not break brace groups. A { without a
    # later } protects nothing.
    function protect_brace_commas(s,    out,i,ch,depth,has_close,j) {
      out = ""; depth = 0
      for (i = 1; i <= length(s); i++) {
        ch = substr(s, i, 1)
        if (ch == "{") {
          has_close = 0
          for (j = i + 1; j <= length(s); j++)
            if (substr(s, j, 1) == "}") { has_close = 1; break }
          if (has_close) depth++
          else { out = out ch; continue }
        }
        else if (ch == "}") { if (depth > 0) depth-- }
        else if (ch == "," && depth > 0) { ch = "\001" }
        out = out ch
      }
      return out
    }
    function restore_brace_commas(s) { gsub(/\001/, ",", s); return s }
    function emit_outside(text,    n,k,c,a) {
      gsub(/'"$(printf '\xe2\x86\x92')"'/, " ", text)
      gsub(/->|=>/, " ", text)
      text = protect_brace_commas(text)
      gsub(/[][|<>(),;"'"'"']/, " ", text)
      n = split(text, a, /[ \t]+/)
      for (k = 1; k <= n; k++) {
        c = clean(restore_brace_commas(a[k]))
        if (c != "" && c !~ /^#/) expand_brace("f\t" c)
      }
    }
    function emit_span(span,    c,n,sp,k,np,pieces,p) {
      if (span == "") return
      # When the span has blanks or tabs, its parts carry the actual paths
      # in text order and are emitted first; the whole span follows.
      if (span ~ /[ \t]/) {
        n = split(span, sp, /[ \t]+/)
        for (k = 1; k <= n; k++) {
          c = clean(sp[k])
          if (c != "") expand_brace("s\t" c)
        }
      }
      c = clean(span)
      if (c != "") expand_brace("f\t" c)
      # Commas and semicolons separate paths too; the pieces are read
      # in addition, so no stack or name of the whole span is lost.
      np = split(protect_brace_commas(span), pieces, /[ \t]*[,;][ \t]*/)
      if (np > 1)
        for (p = 1; p <= np; p++)
          emit_span(restore_brace_commas(pieces[p]))
    }
    { sub(/\r$/, "") }
    # A fence line whose marker is closed on the same line is no fence;
    # its content is read as a path.
    lvl > 0 && /^[[:space:]]*(```|~~~)/ {
      _mk = ($0 ~ /^[[:space:]]*```/) ? "```" : "~~~"
      _after = $0; sub(/^[[:space:]]*(```|~~~)/, "", _after)
      if (index(_after, _mk) > 0) {
        # One-line fence: extract content between markers.
        sub(/^[[:space:]]*(```|~~~)/, "", $0)
        sub(/(```|~~~).*/, "", $0)
        # Fall through to content processing.
      } else {
        fence = !fence; next
      }
    }
    !fence {
      _lb = 0; _t = $0
      while (substr(_t, 1, 1) == " " && _lb < 4) { _lb++; _t = substr(_t, 2) }
      _next_ch = substr(_t, 1, 1)
      if (_lb <= 3 && _next_ch == "#") {
        _h = 0
        while (substr(_t, _h + 1, 1) == "#") _h++
        _sep = substr(_t, _h + 1, 1)
        if (_h > 0 && (_sep == " " || _sep == "\t")) {
          # Level 1 is the title: it ends an open section but never opens one.
          if (lvl > 0 && _lb == 0 && _h <= lvl) lvl = 0
          if (_h == 1) next
          if (lvl == 0 && tolower($0) ~ /file[[:space:]-]+list/) {
            lvl = _h; found = 1; $0 = substr(_t, _h + 2)
          } else if (lvl > 0) {
            $0 = substr(_t, _h + 2)
          } else { next }
        }
      }
      # Bold label: **File List:** or **File List** as the whole line.
      if (lvl == 0 && $0 ~ /^\*\*[Ff]ile[[:space:]-]*[Ll]ist[*:]*\*\*[[:space:]:.]*$/) {
        lvl = 2; found = 1; next
      }
    }
    lvl > 0 {
      line = $0
      # Walk left-to-right: outside text before each span, the span, then
      # the remaining outside text. Preserves the order of first mention.
      while ((i = index(line, "`")) > 0) {
        emit_outside(substr(line, 1, i - 1))
        line = substr(line, i + 1)
        j = index(line, "`")
        if (j == 0) {
          emit_outside(line)
          line = ""; break
        }
        emit_span(substr(line, 1, j - 1))
        line = substr(line, j + 1)
      }
      emit_outside(line)
    }
    END { print "n\t" (found ? "1" : "0") }
  ' "$STORY_FILE" > "$_ps_fl" 2>"$_WORKDIR/fl-stderr" || {
    _fl_diag="$(tail -1 "$_WORKDIR/fl-stderr" 2>/dev/null | head -c 300)"
    printf 'ac-coverage-analyzer.sh: cannot read the File List of %s: %s (exit 1)\n' \
      "$STORY_FILE" "$_fl_diag" >&2
    exit 1
  }
  # The last line is the found-record (n<TAB>0 or n<TAB>1). The reading
  # loop skips it. When it is missing (awk cut off but exited 0), refuse.
  _fl_found="$(tail -1 "$_ps_fl" | cut -f2)"
  case "$(tail -1 "$_ps_fl")" in
    n"$(printf '\t')"0|n"$(printf '\t')"1) ;;
    *) printf 'ac-coverage-analyzer.sh: cannot read the File List of %s: incomplete (exit 1)\n' "$STORY_FILE" >&2
       exit 1 ;;
  esac
  if [ "$_fl_found" != "1" ]; then
    printf 'note: no File List section in the story; only the map was read (%s)\n' "$STORY_FILE" >&2
  fi

  # Build output: passed stacks, then inferred stacks (first-mention order),
  # then undecided paths.
  _ps_seen_stacks="$_STACK_SEEN"
  _ps_out_stacks=""
  _ps_out_undecided=""
  # Newline-separated seen list (a space separator loses a name that is a
  # substring of another).
  _ps_seen_undecided="
"

  # _ps_process_path <path> <source: map|fl|fl_part>
  _ps_process_path() {
    local _p="$1" _src="$2" _s
    _s="$(_ps_stack_of "$_p")" || true
    if [ -n "$_s" ]; then
      case "$_ps_seen_stacks" in
        *" $_s "*) ;;  # already seen
        *)
          _ps_seen_stacks="$_ps_seen_stacks$_s "
          _ps_out_stacks="${_ps_out_stacks}--stack
$_s
"
          ;;
      esac
    else
      # Map files are always undecided when no stack matches; full File List
      # entries only when they look like test files by name; span-part entries
      # (fl_part) are never undecided — they only add stacks.
      local _undecided=0
      if [ "$_src" = "map" ]; then
        _undecided=1
      elif [ "$_src" = "fl" ] && _ps_looks_like_test "$_p"; then
        _undecided=1
      fi
      if [ "$_undecided" -eq 1 ]; then
        case "$_ps_seen_undecided" in
          *"
$_p
"*) ;;  # already seen
          *)
            _ps_seen_undecided="$_ps_seen_undecided$_p
"
            _ps_out_undecided="${_ps_out_undecided}--undecided
$_p
"
            ;;
        esac
      fi
    fi
  }

  # Process map files.
  while IFS= read -r _mf; do
    [ -n "$_mf" ] || continue
    _ps_process_path "$_mf" map
  done < "$_ps_files"
  # Process File List paths (tab-separated: type<TAB>path). The found-record
  # (type n) is skipped; it stays in the file.
  while IFS="$(printf '\t')" read -r _fl_type _flp; do
    [ -n "$_flp" ] || continue
    case "$_fl_type" in
      s) _ps_process_path "$_flp" fl_part ;;
      n) ;;
      *) _ps_process_path "$_flp" fl ;;
    esac
  done < "$_ps_fl"

  # Print passed stacks first.
  if [ "$_STACKS_COUNT" -gt 0 ]; then
    while IFS= read -r _ps; do
      [ -n "$_ps" ] || continue
      printf '%s\n%s\n' '--stack' "$_ps"
    done <<EOF
$_STACKS
EOF
  fi
  # Then inferred stacks.
  if [ -n "$_ps_out_stacks" ]; then
    printf '%s' "$_ps_out_stacks"
  fi
  # Then undecided paths.
  if [ -n "$_ps_out_undecided" ]; then
    printf '%s' "$_ps_out_undecided"
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# Stopwords list (shared between shell and awk)
# Stopwords are stripped so single-word phrases like "user" or "submit" do not
# produce false PARTIALLY MET matches against unrelated test identifiers.
# "when", "then", "given" are included because the G/W/T keywords themselves
# carry no semantic value once the phrase has been split.
# ---------------------------------------------------------------------------

_STOPWORDS_LIST="a an the is are was were to of in on with for that it and or but not when then given should must can will be"
_STOPWORDS=" $_STOPWORDS_LIST "

_is_stopword() {
  case "$_STOPWORDS" in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

# ---------------------------------------------------------------------------
# Read story priority from YAML frontmatter (default P1)
# Priority determines severity of NOT MET findings: P0 stories get "critical"
# severity on primary AC gaps; P1/P2 get "warning". The resolver's blocking
# decision uses the finding's `blocking` flag (always true for primary NOT MET),
# not severity, so the severity difference is informational for triage ordering.
# ---------------------------------------------------------------------------

_read_priority() {
  local prio
  prio="$(sed -n '/^---/,/^---/{ s/^priority:[[:space:]]*["'"'"']*\([^"'"'"']*\)["'"'"']*/\1/p; }' "$STORY_FILE" 2>/dev/null | head -1 | tr -d '[:space:]')"
  case "$prio" in
    P0|P1|P2|P3) printf '%s' "$prio" ;;
    *) printf 'P1' ;;
  esac
}

PRIORITY="$(_read_priority)"

# ---------------------------------------------------------------------------
# Parse ACs from the story file
# ---------------------------------------------------------------------------

# Each line: AC_ID<TAB>IS_EDGE<TAB>HAS_GWT<TAB>AC_TEXT_AFTER_COLON

# AC id allowlist: must match ^AC[A-Za-z0-9_-]*$
_valid_ac_id() {
  case "$1" in
    AC*) ;;
    *) return 1 ;;
  esac
  # Check that the remaining chars (after AC) are only alphanumerics, underscore, hyphen
  local rest
  rest="$(printf '%s' "$1" | sed 's/^AC//')"
  case "$rest" in
    *[!A-Za-z0-9_-]*) return 1 ;;
    *) return 0 ;;
  esac
}

# Extract ACs — accept both unchecked (- [ ]) and checked (- [x]/- [X]) forms
: > "$_AC_LIST"
: > "$_NDJSON_AC"
: > "$_NDJSON_FINDINGS"

# Track blocking findings from truncation, duplicate, or malformed-with-GWT.
# When set to 1, the aggregate status will be "failed" even if no AC is NOT MET.
_has_blocking_finding=0

# Track seen AC ids for duplicate detection
_seen_ac_ids=""

while IFS= read -r line; do
  # Extract the text between the first ** pair (the bold label).
  _bold_text="$(printf '%s' "$line" | sed -n 's/^- \[[ xX]\] \*\*\([^*]*\)\*\*.*/\1/p')"
  if [ -z "$_bold_text" ]; then
    # The label contains '*' or its bold is never closed. Never drop the
    # line silently: take the text up to the last closing ** (labels with
    # '*'), else everything after the opening ** (unclosed bold), and let
    # the id checks below classify it.
    _bold_text="$(printf '%s' "$line" | sed -n 's/^- \[[ xX]\] \*\*\(.\{1,\}\)\*\*.*/\1/p')"
    if [ -z "$_bold_text" ]; then
      _bold_text="$(printf '%s' "$line" | sed -n 's/^- \[[ xX]\] \*\*\(.\{1,\}\)/\1/p')"
    fi
    [ -n "$_bold_text" ] || continue
  fi

  # Take the leading token matching AC followed by at least one id character
  # as the id. Decorated forms like "AC2 — Export works:" or "AC1 (P0):"
  # yield AC2 / AC1. Bare "AC" without a suffix is treated as malformed.
  ac_id="$(printf '%s' "$_bold_text" | sed -n 's/^\(AC[A-Za-z0-9_-][A-Za-z0-9_-]*\).*/\1/p')"

  # A line whose bold label has no leading AC token is malformed.
  if [ -z "$ac_id" ] || ! _valid_ac_id "$ac_id"; then
    # Malformed AC id: check if it has Given/When/Then structure.
    # With G/W/T → fail closed (blocking finding); without → skipped + non-blocking warning.
    _malformed_label="$(printf '%s' "$_bold_text" | sed 's/[^[:alnum:]]*$//')"
    _ac_body_m="$(printf '%s' "$line" | sed 's/^[^*]*\*\*[^*]*\*\*[[:space:]]*//')"
    _ac_body_m_lower="$(printf '%s' "$_ac_body_m" | tr '[:upper:]' '[:lower:]')"
    _has_gwt_m=0
    if printf '%s' " $_ac_body_m_lower" | grep -qE '[[:space:]]given[[:space:]]' 2>/dev/null && \
       printf '%s' " $_ac_body_m_lower" | grep -qE '[[:space:]]when[[:space:]]' 2>/dev/null && \
       printf '%s' " $_ac_body_m_lower" | grep -qE '[[:space:]]then[[:space:]]' 2>/dev/null; then
      _has_gwt_m=1
    fi
    if [ "$_has_gwt_m" -eq 1 ]; then
      # Malformed label with valid criterion structure: fail closed
      jq -nc --arg id "$_malformed_label" \
        '{"ac_id": $id, "matched": false, "test_count": 0, "status": "skipped", "skip_reason": "Malformed AC id with valid criterion structure"}' \
        >> "$_NDJSON_AC"
      jq -nc --arg id "$_malformed_label" \
        '{"rule": "ac-coverage-malformed", "severity": "critical", "blocking": true, "message": ("Malformed AC id with valid criterion structure: " + $id)}' \
        >> "$_NDJSON_FINDINGS"
      _has_blocking_finding=1
    else
      # No G/W/T structure: skipped with non-blocking ac-quality warning
      jq -nc --arg id "$_malformed_label" \
        '{"ac_id": $id, "matched": false, "test_count": 0, "status": "skipped", "skip_reason": "Malformed AC id (does not match allowlist)"}' \
        >> "$_NDJSON_AC"
      jq -nc --arg id "$_malformed_label" \
        '{"rule": "ac-quality", "severity": "warning", "blocking": false, "message": ("Malformed AC id: " + $id)}' \
        >> "$_NDJSON_FINDINGS"
    fi
    continue
  fi

  # Truncation detection: a label whose extracted id is followed by '.' and an
  # alphanumeric (e.g. AC1.1, AC1.2) has a dotted continuation that collapsed
  # to the shorter token. Fail closed with a blocking finding.
  # ac_id contains only [A-Za-z0-9_-] (validated), so parameter expansion is safe.
  _rest_after_id="${_bold_text#"$ac_id"}"
  case "$_rest_after_id" in
    .[A-Za-z0-9]*)
      jq -nc --arg id "$ac_id" --arg label "$(printf '%s' "$_bold_text" | sed 's/[^[:alnum:].:]*$//')" \
        '{"ac_id": $id, "matched": false, "test_count": 0, "status": "skipped", "skip_reason": "Truncated label (dotted continuation)"}' \
        >> "$_NDJSON_AC"
      jq -nc --arg id "$ac_id" --arg label "$(printf '%s' "$_bold_text" | sed 's/[^[:alnum:].:]*$//')" \
        '{"rule": "ac-coverage-truncated", "severity": "critical", "blocking": true, "message": ("Truncated AC id: label " + $label + " collapsed to " + $id)}' \
        >> "$_NDJSON_FINDINGS"
      _has_blocking_finding=1
      continue
      ;;
  esac

  # Duplicate AC id detection: a repeated id (literal or produced by
  # truncation) is a blocking finding so the resolver does not APPROVE.
  case "$_seen_ac_ids" in
    *"|$ac_id|"*)
      jq -nc --arg id "$ac_id" \
        '{"rule": "ac-coverage-duplicate", "severity": "critical", "blocking": true, "message": ("Duplicate AC id: " + $id)}' \
        >> "$_NDJSON_FINDINGS"
      _has_blocking_finding=1
      # Skip the duplicate — the first occurrence is authoritative
      continue
      ;;
  esac
  _seen_ac_ids="${_seen_ac_ids}|${ac_id}|"

  # Edge-case detection: an id is an edge case only when it is exactly
  # "AC-EC" followed by digits and at most one lowercase letter (AC-EC3,
  # AC-EC6a), matched case-sensitively. Every other id, including ids such
  # as AC-SEC1, is a primary AC. Letters are spelled out because a [a-z]
  # range can match uppercase letters in some locales under bash 3.2.
  is_edge=0
  case "$ac_id" in
    AC-EC[0-9]*)
      _ec_rest="${ac_id#AC-EC}"
      case "$_ec_rest" in
        *[abcdefghijklmnopqrstuvwxyz]) _ec_rest="${_ec_rest%?}" ;;
      esac
      case "$_ec_rest" in
        ''|*[!0123456789]*) ;;
        *) is_edge=1 ;;
      esac
      ;;
  esac

  # Text after `:**` (the AC body)
  ac_text="$(printf '%s' "$line" | sed 's/^[^*]*\*\*[^*]*\*\*[[:space:]]*//')"

  # Check for Given/When/Then structure (case-insensitive) in ac_text.
  # Keywords must be followed by a space (actual clause content), not just
  # present as substrings in a compound like "Given/When/Then".
  has_gwt=0
  ac_lower="$(printf '%s' "$ac_text" | tr '[:upper:]' '[:lower:]')"
  if printf '%s' " $ac_lower" | grep -qE '[[:space:]]given[[:space:]]' 2>/dev/null && \
     printf '%s' " $ac_lower" | grep -qE '[[:space:]]when[[:space:]]' 2>/dev/null && \
     printf '%s' " $ac_lower" | grep -qE '[[:space:]]then[[:space:]]' 2>/dev/null; then
    has_gwt=1
  fi

  printf '%s\t%s\t%s\t%s\n' "$ac_id" "$is_edge" "$has_gwt" "$ac_text" >> "$_AC_LIST"
done < <(grep '^- \[[ xX]\] \*\*AC' "$STORY_FILE" 2>/dev/null || true)

AC_COUNT=0
# Count both valid ACs (in _AC_LIST) and malformed ones (in _NDJSON_AC)
while IFS= read -r _; do
  AC_COUNT=$((AC_COUNT + 1))
done < "$_AC_LIST"
_malformed_count=0
if [ -s "$_NDJSON_AC" ]; then
  while IFS= read -r _; do
    _malformed_count=$((_malformed_count + 1))
  done < "$_NDJSON_AC"
fi
AC_COUNT=$((AC_COUNT + _malformed_count))

# ---------------------------------------------------------------------------
# Discover test files
# ---------------------------------------------------------------------------

_find_tests() {
  local dir="$1" stack="$2"
  local find_cmd="find"
  local use_timeout=0
  if command -v timeout >/dev/null 2>&1; then
    find_cmd="timeout 30 find"
    use_timeout=1
  else
    printf 'ac-coverage-analyzer.sh: timeout command not found; running find uncapped (bounded by --test-dir)\n' >&2
  fi

  local find_rc=0 find_diag=""
  case "$stack" in
    ts-dev)
      # Suffix form anywhere, plus any script file under a __tests__
      # directory. __tests__ candidates are re-checked against the test root
      # after discovery.
      $find_cmd "$dir" -type f \( \
        -name '*.test.ts' -o -name '*.test.tsx' -o -name '*.test.js' -o -name '*.test.jsx' \
        -o -name '*.spec.ts' -o -name '*.spec.tsx' -o -name '*.spec.js' -o -name '*.spec.jsx' \
        -o \( -path '*/__tests__/*' \( -name '*.ts' -o -name '*.tsx' -o -name '*.js' -o -name '*.jsx' \) \) \
      \) 2>"$_FIND_ERR" || find_rc=$?
      ;;
    java-dev)
      $find_cmd "$dir" -type f -path '*/src/test/*' -name '*Test.java' 2>"$_FIND_ERR" || find_rc=$?
      ;;
    python-dev)
      $find_cmd "$dir" -type f \( -name 'test_*.py' -o -name '*_test.py' \) 2>"$_FIND_ERR" || find_rc=$?
      ;;
    go-dev)
      $find_cmd "$dir" -type f -name '*_test.go' 2>"$_FIND_ERR" || find_rc=$?
      ;;
    flutter-dev)
      $find_cmd "$dir" -type f -path '*/test/*' -name '*_test.dart' 2>"$_FIND_ERR" || find_rc=$?
      ;;
    mobile-dev)
      $find_cmd "$dir" -type f \( -name '*Tests.swift' -o -name '*Test.kt' \) 2>"$_FIND_ERR" || find_rc=$?
      ;;
    angular-dev)
      $find_cmd "$dir" -type f \( \
        -name '*.spec.ts' -o -name '*.spec.js' -o -name '*.test.ts' -o -name '*.test.js' \
      \) 2>"$_FIND_ERR" || find_rc=$?
      ;;
    bash-dev)
      $find_cmd "$dir" -type f -name '*.bats' 2>"$_FIND_ERR" || find_rc=$?
      ;;
    embedded-dev)
      $find_cmd "$dir" -type f \( -name '*_test.c' -o -name '*_test.cpp' \) 2>"$_FIND_ERR" || find_rc=$?
      ;;
    *)
      printf 'ac-coverage-analyzer.sh: unknown stack: %s (exit 1)\n' "$stack" >&2
      exit 1
      ;;
  esac
  # Any non-zero discovery status fails the analyzer. A partial traversal
  # (timeout, permission or I/O error) is never a complete test inventory:
  # tests it missed would be reported as uncovered ACs, and tests it found
  # before the error could still mark every AC as covered.
  if [ "$find_rc" -ne 0 ]; then
    local _stack_msg=""
    if [ "$_STACKS_COUNT" -gt 1 ]; then
      _stack_msg=" for stack $stack"
    fi
    if [ "$find_rc" -eq 124 ] && [ "$use_timeout" -eq 1 ]; then
      printf 'ac-coverage-analyzer.sh: test discovery timed out%s (exit 1)\n' "$_stack_msg" >&2
    else
      find_diag="$(head -n 3 "$_FIND_ERR" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')" || find_diag=""
      printf 'ac-coverage-analyzer.sh: test discovery failed%s (find exit %d)%s (exit 1)\n' \
        "$_stack_msg" "$find_rc" "${find_diag:+: $find_diag}" >&2
    fi
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Extract test identifiers from a file
#
# Non-zero when the file cannot be read or a tool fails, zero when a readable
# file has no tests. The file is copied first: cat reports every failed read,
# while grep also uses its exit code to say that nothing matched.
#
# The names are complete only for a file without NUL bytes. grep takes such a
# file for binary data and may stop in the middle of it with exit code 0, and
# grep, sed and awk differ in what they do with the byte. Such a file is
# therefore refused; see _search_nuls.
# ---------------------------------------------------------------------------

# _search_nuls <file or folder> — write the NUL bytes of the file, or of all
# files in the folder, to $_NULS. One search covers all copies, so it costs no
# extra process for each test file.
_search_nuls() {
  find "$1" -type f -exec cat {} + | tr -dc '\000' > "$_NULS"
}

# _names_in_copy <grep pattern> <sed expression>
_names_in_copy() {
  local rcs=""
  # grep exits 1 for "no match" and 2 or more for an error; sed must succeed.
  # A copy that cannot be opened leaves rcs empty.
  { grep -oE "$1" | sed "$2"; rcs="${PIPESTATUS[*]}"; } < "$_TEST_COPY"
  case "$rcs" in
    "0 0"|"1 0") return 0 ;;
    *) return 1 ;;
  esac
}

_extract_identifiers() {
  local file="$1" stack="$2"
  cat "$file" > "$_TEST_COPY" || return 1
  case "$stack" in
    ts-dev|angular-dev)
      _names_in_copy '(it|test|describe)[[:space:]]*\([[:space:]]*['"'"'"]([^'"'"'"]+)' \
        "s/^[^'\"]*['\"]//; s/['\"]$//"
      ;;
    java-dev)
      _names_in_copy '(public|private|protected)?[[:space:]]*void[[:space:]]+(test[A-Za-z0-9_]+)' \
        's/.*[[:space:]]//'
      ;;
    python-dev)
      _names_in_copy 'def[[:space:]]+(test_[A-Za-z0-9_]+)' \
        's/^def[[:space:]]*//'
      ;;
    go-dev)
      _names_in_copy 'func[[:space:]]+(Test[A-Za-z0-9_]+)' \
        's/^func[[:space:]]*//'
      ;;
    flutter-dev)
      _names_in_copy '(test|testWidgets)[[:space:]]*\([[:space:]]*['"'"'"]([^'"'"'"]+)' \
        "s/^[^'\"]*['\"]//; s/['\"]$//"
      ;;
    bash-dev)
      _names_in_copy '@test[[:space:]]+"([^"]+)"' \
        's/^@test[[:space:]]*"//; s/"$//'
      ;;
    mobile-dev)
      case "$file" in
        *.kt)
          # Kotlin: functions annotated @Test, @ParameterizedTest or
          # @RepeatedTest (on the same or a preceding line), including
          # backtick-quoted names, plus unannotated functions named test...
          awk '
            /@(org\.junit\.(jupiter\.api\.)?)?(Parameterized|Repeated)?Test([^A-Za-z0-9_]|$)/ { pending = 1 }
            {
              line = $0
              if (match(line, /(^|[^A-Za-z0-9_])fun[ \t]+`[^`]+`/)) {
                name = substr(line, RSTART, RLENGTH)
                sub(/^[^`]*`/, "", name)
                sub(/`$/, "", name)
              } else if (match(line, /(^|[^A-Za-z0-9_])fun[ \t]+[A-Za-z_][A-Za-z0-9_]*/)) {
                name = substr(line, RSTART, RLENGTH)
                sub(/^.*[ \t]/, "", name)
              } else {
                next
              }
              if (pending || name ~ /^test/) print name
              pending = 0
            }
          ' < "$_TEST_COPY"
          ;;
        *)
          _names_in_copy 'func[[:space:]]+(test[A-Za-z0-9_]+)' \
            's/^func[[:space:]]*//'
          ;;
      esac
      ;;
    embedded-dev)
      _names_in_copy 'void[[:space:]]+(test_[A-Za-z0-9_]+)' \
        's/^void[[:space:]]*//'
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Build (file, identifier) pairs
# ---------------------------------------------------------------------------

_test_files="$_WORKDIR/testfiles"

# Discovery always walks the physical test root, never the --test-dir string
# as given. Every discovered path is then absolute, so the directory patterns
# below see the same path whether --test-dir is absolute, relative, or "."
# from inside the root. Whether a directory pattern applies is decided only
# from the part of the path at or below the test root (see the loop below).
_test_root_phys="$(cd "$TEST_DIR" 2>/dev/null && pwd -P)" || {
  printf 'ac-coverage-analyzer.sh: --test-dir not accessible: %s (exit 1)\n' "$TEST_DIR" >&2
  exit 1
}

# Unknown stack: reported after --test-dir, by calling _find_tests with the
# bad value (newlines shown as blanks). This keeps today's order: a broken
# map is reported first (map loading above), then --test-dir, then the stack.
if [ "$_HAS_BAD_STACK" -eq 1 ]; then
  _find_tests "$_test_root_phys" "$_BAD_DISPLAY" > /dev/null
  exit 1
fi

# Attribution namespace. Attribution and AC path matching use a stable,
# repository-relative path: relative to the git work tree that contains the
# test root, or to the test root itself outside a git work tree. The name of
# the checkout, or of any directory above it, is never part of that path, so
# an absolute and a relative --test-dir give the same result. The physical
# path is used only to read the file.
_ns_prefix=""
_repo_top=""
if command -v git >/dev/null 2>&1; then
  _repo_top="$(git -C "$_test_root_phys" rev-parse --show-toplevel 2>/dev/null)" || _repo_top=""
fi
if [ -n "$_repo_top" ]; then
  _repo_top="$(cd "$_repo_top" 2>/dev/null && pwd -P)" || _repo_top=""
fi
if [ -n "$_repo_top" ]; then
  case "$_test_root_phys" in
    "$_repo_top"/*) _ns_prefix="${_test_root_phys#"$_repo_top"/}/" ;;
  esac
fi
_test_root_base="${_test_root_phys##*/}"

# Run discovery per stack, build testfiles with physical<TAB>namespace<TAB>stack.
# All lines go into the unsorted file in stack order; one awk pass keeps the
# first line per physical path (first stack wins), then sort. This avoids the
# quadratic _phys_seen string and handles paths with blanks correctly.
# ts-dev and angular-dev overlap and read names alike.

_process_raw_for_stack() {
  local _pstack="$1"
  while IFS= read -r tf; do
    [ -n "$tf" ] || continue
    _rel="${tf#"$_test_root_phys"}"
    while :; do
      case "$_rel" in /*) _rel="${_rel#/}" ;; *) break ;; esac
    done
    # Directory forms count only when the directory sits at or below the test
    # root, or the test root is itself that directory. A directory of the same
    # name above the test root confers nothing.
    case "$_pstack" in
      ts-dev)
        case "${tf##*/}" in
          *.test.*|*.spec.*) ;;
          *)
            case "/$_rel" in
              */__tests__/*) ;;
              *) [ "$_test_root_base" = "__tests__" ] || continue ;;
            esac
            ;;
        esac
        ;;
      flutter-dev)
        case "/$_rel" in
          */test/*) ;;
          *) [ "$_test_root_base" = "test" ] || continue ;;
        esac
        ;;
    esac
    printf '%s\t%s\t%s\n' "$tf" "${_ns_prefix}${_rel}" "$_pstack"
  done
}

: > "$_test_files.unsorted"
while IFS= read -r _disc_stack; do
  [ -n "$_disc_stack" ] || continue
  _find_tests "$_test_root_phys" "$_disc_stack" > "$_WORKDIR/testfiles-raw-one"
  _process_raw_for_stack "$_disc_stack" < "$_WORKDIR/testfiles-raw-one" >> "$_test_files.unsorted"
done <<EOF
$_STACKS
EOF
# Keep the first line per physical path. The key is the line without its
# last field, so that X.test.ts and X.test.ts<TAB>z.test.ts are two files.
awk -F '\t' '{k=$0; sub(/\t[^\t]*$/,"",k)} !seen[k]++' "$_test_files.unsorted" | sort > "$_test_files"

_test_file_count=0
while IFS= read -r _; do
  _test_file_count=$((_test_file_count + 1))
done < "$_test_files"

# Warn on defaulted stack with 0 files
if [ "$_STACK_DEFAULTED" = "1" ] && [ "$_test_file_count" -eq 0 ]; then
  printf 'ac-coverage-analyzer.sh: --stack defaulted to ts-dev and found 0 test files; pass --stack explicitly\n' >&2
fi

_pairs_fail() {
  printf 'ac-coverage-analyzer.sh: building the list of test names failed: %s (exit 1)\n' "$1" >&2
  exit 1
}

# Build pairs: file<TAB>identifier (one per line), sorted for determinism
#
# The loop writes to a file, never into a pipe: when a child process ends while
# a shell builtin waits on a full pipe, bash 3.2 on macOS fails that write with
# "Interrupted system call", which stopped the analyzer at random. A test file
# that cannot be read stops it as well: its tests must not just be missing from
# the result. As a safeguard, the files read, the lines written and the lines
# sorted are counted, so a short list can never pass as complete.
#
# Each file keeps its own copy, so that the search for NUL bytes after the loop
# sees exactly the bytes the names were taken from.
mkdir "$_TEST_COPIES"
_pairs_files=0
_pairs_written=0
_TAB="$(printf '\t')"
while IFS= read -r _line; do
  _pairs_files=$((_pairs_files + 1))
  [ -n "$_line" ] || continue
  _fs="${_line##*"$_TAB"}"
  _rest="${_line%"$_TAB"*}"
  tf="${_rest%%"$_TAB"*}"
  ns="${_rest#*"$_TAB"}"
  # The end line, which no test name can equal, is written only after the
  # names were taken without an error. Without it the names are not complete.
  _names_end="$_WORKDIR $_pairs_files"
  _names_complete=0
  _TEST_COPY="$_TEST_COPIES/$_pairs_files"
  { _extract_identifiers "$tf" "$_fs" && printf '%s\n' "$_names_end"; } > "$_NAMES" || true
  while IFS= read -r ident; do
    [ "$ident" != "$_names_end" ] || { _names_complete=1; break; }
    [ -n "$ident" ] || continue
    printf '%s\t%s\n' "$ns" "$ident" || _pairs_fail "cannot write the unsorted list"
    _pairs_written=$((_pairs_written + 1))
  done < "$_NAMES" || true
  [ "$_names_complete" -eq 1 ] || _pairs_fail "cannot read the test names of $ns"
done < "$_test_files" > "$_PAIRS_RAW" || _pairs_fail "cannot read the test files or cannot write the unsorted list"
[ "$_pairs_files" -eq "$_test_file_count" ] \
  || _pairs_fail "$_pairs_files of $_test_file_count test files read"

_search_nuls "$_TEST_COPIES" || _pairs_fail "cannot search the test files for NUL bytes"
if [ -s "$_NULS" ]; then
  _nul_file=0
  while IFS= read -r _line; do
    _fs="${_line##*"$_TAB"}"; _rest="${_line%"$_TAB"*}"; tf="${_rest%%"$_TAB"*}"; ns="${_rest#*"$_TAB"}"
    _nul_file=$((_nul_file + 1))
    _search_nuls "$_TEST_COPIES/$_nul_file" || break
    [ ! -s "$_NULS" ] || _pairs_fail "the test file $ns holds a NUL byte"
  done < "$_test_files"
  _pairs_fail "cannot find the test file that holds a NUL byte"
fi

sort "$_PAIRS_RAW" > "$_TEST_PAIRS" || _pairs_fail "cannot sort the list"
_pairs_raw_count="$(wc -l < "$_PAIRS_RAW")" || _pairs_fail "cannot count the unsorted list"
_pairs_sorted_count="$(wc -l < "$_TEST_PAIRS")" || _pairs_fail "cannot count the sorted list"
[ "$_pairs_raw_count" -eq "$_pairs_written" ] \
  || _pairs_fail "$((_pairs_written)) lines written, $((_pairs_raw_count)) in the unsorted list"
[ "$_pairs_sorted_count" -eq "$_pairs_raw_count" ] \
  || _pairs_fail "$((_pairs_raw_count)) lines written, $((_pairs_sorted_count)) after the sort"

# ---------------------------------------------------------------------------
# Fallback helper: extract content words from a phrase
# ---------------------------------------------------------------------------

_content_words() {
  # Input: phrase text on stdin; output: space-separated content words
  tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]' ' ' | tr -s ' ' | sed 's/^ *//;s/ *$//' | {
    local result="" _cw_save_glob
    _cw_save_glob="$(set +o | grep noglob)" || true
    set -f
    read -r line
    for w in $line; do
      if ! _is_stopword "$w"; then
        if [ -n "$result" ]; then
          result="$result $w"
        else
          result="$w"
        fi
      fi
    done
    eval "$_cw_save_glob" 2>/dev/null || true
    printf '%s' "$result"
  }
}

# ---------------------------------------------------------------------------
# Fallback helper: split AC text into Given/When/Then phrases (positional)
# Returns 3 lines: given_words, when_words, then_words
# ---------------------------------------------------------------------------

_split_gwt() {
  local text="$1"

  # Extract given/when/then phrases using awk (positional keyword order).
  # All keyword matching uses tolower() for portability across awk
  # implementations (gawk, mawk, BSD awk).
  local result
  result="$(printf '%s' "$text" | awk '
  {
    s = $0
    sl = tolower(s)
    # Find first "given"
    gi = index(sl, "given")
    if (gi == 0) { print ""; print ""; print ""; exit }
    rest_after_given = substr(sl, gi + 5)
    orig_after_given = substr(s, gi + 5)
    # Find first "when" after given
    wi = index(rest_after_given, "when")
    if (wi == 0) { print ""; print ""; print ""; exit }
    given_phrase = substr(orig_after_given, 1, wi - 1)
    rest_after_when = substr(rest_after_given, wi + 4)
    orig_after_when = substr(orig_after_given, wi + 4)
    # Find first "then" after when
    ti = index(rest_after_when, "then")
    if (ti == 0) { print ""; print ""; print ""; exit }
    when_phrase = substr(orig_after_when, 1, ti - 1)
    then_phrase = substr(orig_after_when, ti + 4)
    print given_phrase
    print when_phrase
    print then_phrase
  }
  ')"

  local given_phrase when_phrase then_phrase
  given_phrase="$(printf '%s' "$result" | sed -n '1p')"
  when_phrase="$(printf '%s' "$result" | sed -n '2p')"
  then_phrase="$(printf '%s' "$result" | sed -n '3p')"

  local gw ww tw
  gw="$(printf '%s' "$given_phrase" | _content_words)"
  ww="$(printf '%s' "$when_phrase" | _content_words)"
  tw="$(printf '%s' "$then_phrase" | _content_words)"

  printf '%s\n%s\n%s\n' "$gw" "$ww" "$tw"
}

# ---------------------------------------------------------------------------
# Count words in a space-separated string
# ---------------------------------------------------------------------------

_word_count() {
  local count=0 w _wc_save_glob
  _wc_save_glob="$(set +o | grep noglob)" || true
  set -f
  for w in $1; do
    count=$((count + 1))
  done
  eval "$_wc_save_glob" 2>/dev/null || true
  printf '%s' "$count"
}

# ---------------------------------------------------------------------------
# Per-AC matching — single awk pass over all test pairs
#
# Phase 1 (shell): pre-compute per-AC data (O(ACs) subprocesses — bounded).
#   - Skip no-G/W/T ACs with their findings.
#   - Build primary regex and fallback phrase words for each matchable AC.
#   - Write a patterns file: ac_id<TAB>primary_re<TAB>fb_possible<TAB>is_edge<TAB>gw<TAB>ww<TAB>tw
#
# Phase 2 (one awk invocation): read patterns, then read ALL test pairs.
#   - For each pair, check attribution against the story key (bounded regex)
#     and the confirmed map entries.
#   - For attributed pairs, test path and identifier against every AC primary regex.
#   - For ACs with no primary match, normalize identifiers and do fallback
#     word-pair matching entirely inside awk (no per-pair subprocesses).
#   - Collect unattributed pairs and emit their NDJSON in the END block.
#   - Output: ac_id<TAB>primary_count<TAB>fallback_count<TAB>is_edge per AC,
#     plus NDJSON lines for unattributed tests written to a separate file.
#
# Phase 3 (shell): read awk output and write results/findings.
#
# Process count is O(ACs) for shell pre-computation + O(1) for the awk pass,
# independent of the number of test pairs.
# ---------------------------------------------------------------------------

: > "$_FINDINGS"
: > "$_AC_RESULTS"
: > "$_PATTERNS"

_any_not_met=0
_all_skipped=1  # becomes 0 when at least one AC is not skipped

# Phase 1: pre-compute patterns (bounded subprocess count, one per AC)
while IFS="$(printf '\t')" read -r ac_id is_edge has_gwt ac_text; do
  [ -n "$ac_id" ] || continue

  # --- No G/W/T structure -> skipped ---
  if [ "$has_gwt" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\n' "$ac_id" "false" "0" "skipped" >> "$_AC_RESULTS"
    jq -nc --arg id "$ac_id" \
      '{"rule": "ac-quality", "severity": "warning", "blocking": false, "message": ("AC " + $id + " has no Given/When/Then structure")}' \
      >> "$_FINDINGS"
    continue
  fi

  _all_skipped=0

  # Build primary match regex with hyphen/underscore equivalence.
  # Two alternatives enforce the boundary rule:
  #   camelCase position: [a-z]ID([^[:alnum:]]|[A-Z]|$)
  #   standalone position: (^|[^[:alnum:]])ID([^[:alnum:]]|$)
  # This prevents an uppercase letter after the id from matching at a
  # standalone position (e.g. AC1B from start-of-string must not credit AC1).
  ac_id_re="$(printf '%s' "$ac_id" | sed 's/[-_]/[-_]/g')"
  primary_re="[a-z]${ac_id_re}([^[:alnum:]]|[A-Z]|$)|(^|[^[:alnum:]])${ac_id_re}([^[:alnum:]]|$)"

  # Compute fallback phrase words (G/W/T content words)
  gwt_output="$(_split_gwt "$ac_text")"
  given_words="$(printf '%s' "$gwt_output" | sed -n '1p')"
  when_words="$(printf '%s' "$gwt_output" | sed -n '2p')"
  then_words="$(printf '%s' "$gwt_output" | sed -n '3p')"

  # Minimum-pair gate: each phrase must have >= 2 content words.
  gw_count="$(_word_count "$given_words")"
  ww_count="$(_word_count "$when_words")"
  tw_count="$(_word_count "$then_words")"

  _fb_possible=1
  if [ "$gw_count" -lt 2 ] || [ "$ww_count" -lt 2 ] || [ "$tw_count" -lt 2 ]; then
    _fb_possible=0
    given_words=""
    when_words=""
    then_words=""
  fi

  # patterns file: ac_id<TAB>primary_re<TAB>fb_possible<TAB>is_edge<TAB>gw<TAB>ww<TAB>tw
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$ac_id" "$primary_re" "$_fb_possible" "$is_edge" "$given_words" "$when_words" "$then_words" \
    >> "$_PATTERNS"
done < "$_AC_LIST"

# Phase 1b: compute per-AC exclusion suffixes for the boundary check.
# For each AC id, find other story AC ids that extend it (share the same prefix
# followed by additional characters). The awk pass uses these suffixes to reject
# a match whose trailing text continues into a longer id.
_PATTERNS_FINAL="$_WORKDIR/patterns-final"
: > "$_PATTERNS_FINAL"

while IFS="$(printf '\t')" read -r _pid _pre _pfb _pedge _pgw _pww _ptw; do
  [ -n "$_pid" ] || continue
  _excl=""
  # Every parsed id counts, including ids skipped for lacking Given/When/Then:
  # a longer id must protect the shorter one whether or not it is matchable.
  while IFS="$(printf '\t')" read -r _oid _oedge _ogwt _otext; do
    [ -n "$_oid" ] || continue
    if [ "$_oid" != "$_pid" ]; then
      case "$_oid" in
        "${_pid}"?*)
          _suf="${_oid#"${_pid}"}"
          if [ -n "$_excl" ]; then
            _excl="${_excl}|${_suf}"
          else
            _excl="$_suf"
          fi
          ;;
      esac
    fi
  done < "$_AC_LIST"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$_pid" "$_pre" "$_pfb" "$_pedge" "$_pgw" "$_pww" "$_ptw" "$_excl" \
    >> "$_PATTERNS_FINAL"
done < "$_PATTERNS"

# Confirm the map against what discovery found. An entry counts only when its
# file was discovered, its test name was extracted from that file and its AC is
# one of the story's. The confirmed entries go to a file for the awk pass
# (ac_id<TAB>file<TAB>identifier); every other entry is a blocking finding.
: > "$_MAP_PAIRS"
if [ "$_HAS_MAP" -eq 1 ]; then
  cut -f1 "$_AC_LIST" | jq -R '.' > "$_WORKDIR/map-acs"
  cut -f2 "$_test_files" | jq -R '.' > "$_WORKDIR/map-files"
  jq -n -R \
    --slurpfile map "$_MAP_JSON" \
    --slurpfile acs "$_WORKDIR/map-acs" \
    --slurpfile files "$_WORKDIR/map-files" '
    def as_set: reduce .[] as $x ({}; .[$x] = true);
    ($map[0].entries | map(select((has("ref") or has("evidence")) | not) | {ac, file, test}) | unique) as $entries
    | ($entries | map(.file + "\t" + .test) | as_set) as $wanted
    | (reduce inputs as $pair ({}; if $wanted[$pair] then .[$pair] = true else . end)) as $found
    | ($acs | as_set) as $ac_set
    | ($files | as_set) as $file_set
    | $entries | map(
        . as $e
        | .pair = ($e.file + "\t" + $e.test)
        | .problems = [
            (if $ac_set[$e.ac] then empty else "the story has no such AC" end),
            (if $file_set[$e.file] | not then "the file is not a discovered test file"
             elif $found[.pair] | not then "the file has no test with that name"
             else empty end)
          ])
    ' "$_TEST_PAIRS" > "$_MAP_CHECK"
  jq -r '.[] | select(.problems == []) | .ac + "\t" + .pair' "$_MAP_CHECK" > "$_MAP_PAIRS"
  jq -c '.[] | select(.problems != [])
    | {rule: "ac-coverage-map", severity: "critical", blocking: true,
       message: ("test-ac-map.json entry does not match: AC \(.ac), file \(.file), test \"\(.test)\": "
         + (.problems | join("; ")))}' "$_MAP_CHECK" > "$_WORKDIR/map-findings"
  if [ -s "$_WORKDIR/map-findings" ]; then
    cat "$_WORKDIR/map-findings" >> "$_FINDINGS"
    _has_blocking_finding=1
  fi
fi

# ---------------------------------------------------------------------------
# Map entries with a ref
#
# The test file is read at a commit of the integration branch, with git
# commands that change and fetch nothing. The test alone says nothing about the
# reviewed change, so the entry also needs a recorded run, with exit code 0, of
# the guard it tests over that change. An entry that fails any check is a
# blocking finding; it is never treated as an entry without a ref.
# ---------------------------------------------------------------------------

_git_ro() {
  GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0 git -C "$_repo_top" "$@" 2>/dev/null
}


# _round_base <head> — the base recorded in the latest review packet of that
# head. Only the packet header is read; the rest is quoted evidence.
_round_base() {
  local packet n best=0 best_base="" base
  for packet in "${STORY_FILE%/*}"/review-packet-*.md; do
    [ -f "$packet" ] || continue
    n="${packet##*/review-packet-}"
    n="${n%.md}"
    case "$n" in ''|0*|*[!0-9]*) continue ;; esac
    [ "$n" -gt "$best" ] || continue
    base="$(awk -v head="$1" '
      /^## / { exit }
      $1 == "base_sha:" { base = $2 }
      $1 == "head_sha:" { seen = $2 }
      END { if (seen == head) print base }' "$packet")"
    [ -n "$base" ] || continue
    best="$n"
    best_base="$base"
  done
  printf '%s' "$best_base"
}

# _prepare_refs — read once what all entries with a ref share. _ref_blocked
# holds the reason when no such entry can count.
_prepare_refs() {
  local guard="$_SCRIPT_DIR/../../gaia-dev-story/scripts/promotion-chain-guard.sh" out ref
  _ref_blocked="" _ref_branch="" _ref_tip="" _ref_head="" _ref_parent="" _ref_round_base=""
  if [ -z "$_repo_top" ]; then
    _ref_blocked="the reviewed tree is not in a git repository"
    return 0
  fi
  _ref_head="$(_git_ro rev-parse --verify --quiet 'HEAD^{commit}')" || {
    _ref_blocked="the commit under review cannot be read"
    return 0
  }
  out="$(cd "$_repo_top" && PROJECT_PATH="$_repo_top" "$guard" 2>/dev/null)" || out=""
  case "$out" in
    PRESENT:?*) _ref_branch="${out#PRESENT:}" ;;
    *)
      _ref_blocked="the integration branch could not be read from the promotion chain"
      return 0 ;;
  esac
  # The branch on the remote decides; the local one only when there is none.
  for ref in "refs/remotes/origin/$_ref_branch" "refs/heads/$_ref_branch"; do
    _ref_tip="$(_git_ro rev-parse --verify --quiet "$ref^{commit}")" && break
    _ref_tip=""
  done
  if [ -z "$_ref_tip" ]; then
    _ref_blocked="the integration branch $_ref_branch does not exist in the repository"
    return 0
  fi
  # The first parent is the branch before the story only for a commit that is on
  # the integration branch. For any other commit it may leave out earlier
  # commits of the story, so only the base of the review round is accepted.
  if _git_ro merge-base --is-ancestor "$_ref_head" "$_ref_tip"; then
    _ref_parent="$(_git_ro rev-parse --verify --quiet "$_ref_head^1^{commit}")" || _ref_parent=""
  fi
  _ref_round_base="$(_round_base "$_ref_head")"
}

# _ref_problem <ref> <file> <test as JSON> — print why the entry cannot count,
# or nothing. A matching run is left in $_WORKDIR/ref-run.json.
_ref_problem() {
  local ref="$1" file="$2" test_json="$3" copy guard
  local records="${STORY_FILE%/*}/guard-runs.json"
  [ -z "$_ref_blocked" ] || { printf '%s' "$_ref_blocked"; return 0; }
  [ "$(_git_ro cat-file -t "$ref")" = "commit" ] \
    || { printf 'the ref is not a commit of the repository'; return 0; }
  _git_ro merge-base --is-ancestor "$ref" "$_ref_tip" \
    || { printf 'the ref is not on the integration branch %s' "$_ref_branch"; return 0; }

  # git reads a leading ./ or ../ relative to a directory; the map does not.
  case "$file" in
    /*|./*|../*) printf 'the file does not exist at that commit'; return 0 ;;
  esac
  [ "$(_git_ro cat-file -t "$ref:$file")" = "blob" ] \
    || { printf 'the file does not exist at that commit'; return 0; }
  # Find the first passed stack whose pattern matches this file.
  local _ref_matched_stack=""
  while IFS= read -r _rms; do
    [ -n "$_rms" ] || continue
    if _is_test_path "$file" "$_rms"; then
      _ref_matched_stack="$_rms"
      break
    fi
  done <<REFEOF
$_STACKS
REFEOF
  if [ -z "$_ref_matched_stack" ]; then
    if [ "$_STACKS_COUNT" -eq 1 ]; then
      printf 'the file is not a test file of the stack %s' "${_STACKS%%
*}"
    else
      printf 'the file is not a test file of the stacks %s' "$(printf '%s\n' "$_STACKS" | awk 'NR>1{printf ", "}{printf "%s",$0}')"
    fi
    return 0
  fi
  rm -rf "$_WORKDIR/ref-file"
  mkdir "$_WORKDIR/ref-file"
  copy="$_WORKDIR/ref-file/${file##*/}"
  _git_ro cat-file blob "$ref:$file" > "$copy" \
    || { printf 'the file cannot be read at that commit'; return 0; }
  _search_nuls "$copy" \
    || { printf 'the file cannot be searched for NUL bytes'; return 0; }
  [ ! -s "$_NULS" ] || { printf 'the file holds a NUL byte at that commit'; return 0; }
  _extract_identifiers "$copy" "$_ref_matched_stack" > "$_NAMES" \
    || { printf 'the test names of the file cannot be read at that commit'; return 0; }
  jq -R '.' "$_NAMES" > "$_WORKDIR/ref-names"
  jq -e -n --argjson want "$test_json" --slurpfile names "$_WORKDIR/ref-names" \
    '$names | any(. == $want)' > /dev/null \
    || { printf 'the file has no test with that name at that commit'; return 0; }

  if [ ! -e "$records" ] && [ ! -L "$records" ]; then
    printf 'guard-runs.json is missing: record a guard run with record-guard-run.sh'
    return 0
  fi
  if ! "$_SCRIPT_DIR/record-guard-run.sh" --check-format "$records" > "$_WORKDIR/ref-format" 2>/dev/null; then
    printf '%s' "$(head -n 1 "$_WORKDIR/ref-format")"
    [ -s "$_WORKDIR/ref-format" ] || printf 'the format of guard-runs.json could not be checked'
    return 0
  fi
  # The latest run for this file, ref and head counts, so a later failure is
  # never hidden by an earlier pass.
  jq -n --slurpfile rec "$records" --arg file "$file" --arg ref "$ref" \
    --arg head "$_ref_head" --arg parent "$_ref_parent" --arg round "$_ref_round_base" '
    [$rec[0].runs[] | select(.test_file == $file)] as $by_file
    | [$by_file[] | select(.ref == $ref)] as $by_ref
    | [$by_ref[] | select(.head == $head)] as $by_head
    | if $by_file == [] then {problem: "no recorded guard run names this test file (test_file)"}
      elif $by_ref == [] then {problem: "no recorded guard run of this test file names this commit (ref)"}
      elif $by_head == [] then {problem: "the recorded guard run is not over the commit under review \($head) (head)"}
      else $by_head[-1]
        | if .base == .head or (.base != $parent and .base != $round)
            then {problem: "the base of the recorded guard run is neither the first parent of a commit under review that is on the integration branch nor the base of its review round (base)"}
          elif .exit_code != 0
            then {problem: "the recorded guard run failed with exit code \(.exit_code) (exit_code)"}
          else {run: .} end
      end' > "$_WORKDIR/ref-run.json"
  jq -j '.problem // ""' "$_WORKDIR/ref-run.json"
  jq -e '.run' "$_WORKDIR/ref-run.json" > /dev/null || return 0
  guard="$(jq -r '.run.command[0]' "$_WORKDIR/ref-run.json")"
  case "$guard" in
    /*|./*|../*) ;;
    *) [ "$(_git_ro cat-file -t "$ref:$guard")" != "blob" ] || return 0 ;;
  esac
  printf 'the guard of the recorded run does not exist at that commit (command)'
}

: > "$_REF_PAIRS"
_ref_count=0
if [ "$_HAS_MAP" -eq 1 ]; then
  # Checks that need no repository. A ref of any type makes it a ref entry.
  jq --slurpfile acs "$_WORKDIR/map-acs" '
    def plain: explode | all(. >= 32 and . != 127);
    def full_id: type == "string" and length == 40
      and (explode | all((. >= 48 and . <= 57) or (. >= 97 and . <= 102)));
    [.entries[] | select(has("ref")) | {ac, file, test, ref}] | unique
    | map(. as $e
      | .problems = [
          (if $acs | any(. == $e.ac) then empty else "the story has no such AC" end),
          (if .ref | full_id | not then "the ref is not a full 40-character commit id"
           elif (.file | plain) and (.test | plain) | not then "the file or test name has a control character"
           else empty end)]
      | .usable = ((.ref | full_id) and (.file | plain) and (.test | plain)))
    ' "$_MAP_JSON" > "$_REF_ENTRIES"
  _ref_count="$(jq 'length' "$_REF_ENTRIES")"
fi
if [ "$_ref_count" -gt 0 ]; then
  _prepare_refs
  : > "$_WORKDIR/ref-checked"
  _i=0
  while [ "$_i" -lt "$_ref_count" ]; do
    jq --argjson i "$_i" '.[$i]' "$_REF_ENTRIES" > "$_WORKDIR/ref-entry"
    printf '{}\n' > "$_WORKDIR/ref-run.json"
    _problem=""
    if jq -e '.usable' "$_WORKDIR/ref-entry" > /dev/null; then
      _problem="$(_ref_problem "$(jq -r '.ref' "$_WORKDIR/ref-entry")" \
        "$(jq -r '.file' "$_WORKDIR/ref-entry")" "$(jq '.test' "$_WORKDIR/ref-entry")")"
    fi
    jq -c --arg p "$_problem" --slurpfile run "$_WORKDIR/ref-run.json" \
      '.problems += (if $p == "" then [] else [$p] end) | .guard_run = $run[0].run' \
      "$_WORKDIR/ref-entry" >> "$_WORKDIR/ref-checked"
    _i=$((_i + 1))
  done
  jq -s --arg branch "$_ref_branch" '[.[] | select(.problems == [])
    | {ac, file, test, source: "integration-branch", branch: $branch, ref,
       guard_run: (.guard_run | {command, base, head, exit_code, output_sha256, recorded_at})}]' \
    "$_WORKDIR/ref-checked" > "$_REF_COVERED"
  jq -r '.[] | .ac + "\t" + .file + "\t" + .test' "$_REF_COVERED" > "$_REF_PAIRS"
  jq -c 'select(.problems != [])
    | {rule: "ac-coverage-map", severity: "critical", blocking: true,
       message: ("test-ac-map.json entry does not match: AC \(.ac), file \(.file), test \"\(.test)\", ref \(.ref): "
         + (.problems | join("; ")))}' "$_WORKDIR/ref-checked" > "$_WORKDIR/ref-findings"
  if [ -s "$_WORKDIR/ref-findings" ]; then
    cat "$_WORKDIR/ref-findings" >> "$_FINDINGS"
    _has_blocking_finding=1
  fi
fi

# ---------------------------------------------------------------------------
# Map entries that name recorded evidence
#
# Some criteria are checked by a record, not by a test: a reproduction recorded
# before the change, or a CI job that ran the story's tests. A map entry may
# name an entry of ac-evidence.json in the story folder, which only
# record-ac-evidence.sh writes. It counts for its AC when the record is in the
# script's format (a hand-written file is never counted), names the same AC,
# still holds (a reproduction file keeps its recorded sha256; a CI run is bound
# to the commit under review through its merged pull request), and the
# criterion's own text names that kind of check. Any other entry covers nothing
# and gives a blocking finding.
# ---------------------------------------------------------------------------

_EV_ENTRIES="$_WORKDIR/ev-entries.json"
_EV_COVERED="$_WORKDIR/ev-covered.json"
_EV_COUNTS="$_WORKDIR/ev-counts"

# _evidence_kind_named <kind> <criterion text> — the text names the kind of
# check: a reproduction record, or a CI or macOS job run.
_evidence_kind_named() {
  jq -n -e --arg kind "$1" --arg text "$2" '
    ($text | ascii_downcase) as $low
    | if $kind == "reproduction" then ($low | test("reproduc")) and ($low | test("record"))
      elif $kind == "ci-run" then
        (($text | test("(^|[^A-Za-z])CI([^A-Za-z]|$)")) or ($low | test("macos")))
        and ($low | test("(^|[^a-z])(job|run)"))
      else false end' > /dev/null 2>&1
}

# _evidence_problem <evidence id> <AC id> — print why the entry cannot count, or
# nothing. A counted entry is left in $_WORKDIR/ev-entry.json.
_evidence_problem() {
  local id="$1" ac="$2" records="${STORY_FILE%/*}/ac-evidence.json" kind text root file now head
  local recorder="$_SCRIPT_DIR/record-ac-evidence.sh"
  if [ ! -e "$records" ] && [ ! -L "$records" ]; then
    printf 'ac-evidence.json is missing: record the evidence with record-ac-evidence.sh'
    return 0
  fi
  if ! "$recorder" --check-format "$records" > "$_WORKDIR/ev-format" 2>/dev/null; then
    printf '%s' "$(head -n 1 "$_WORKDIR/ev-format")"
    [ -s "$_WORKDIR/ev-format" ] || printf 'the format of ac-evidence.json could not be checked'
    return 0
  fi
  jq -c --arg id "$id" 'first(.entries[] | select(.id == $id)) // empty' "$records" \
    > "$_WORKDIR/ev-entry.json" 2>/dev/null || : > "$_WORKDIR/ev-entry.json"
  if [ ! -s "$_WORKDIR/ev-entry.json" ]; then
    printf 'ac-evidence.json has no entry %s' "$id"
    return 0
  fi
  if [ "$(jq -r '.ac' "$_WORKDIR/ev-entry.json")" != "$ac" ]; then
    printf 'the evidence entry %s was recorded for %s, not for %s' "$id" "$(jq -r '.ac' "$_WORKDIR/ev-entry.json")" "$ac"
    return 0
  fi
  kind="$(jq -r '.kind' "$_WORKDIR/ev-entry.json")"
  text="$(awk -F '\t' -v id="$ac" '$1 == id { print $4; exit }' "$_AC_LIST")"
  if ! _evidence_kind_named "$kind" "$text"; then
    case "$kind" in
      reproduction) printf 'the criterion text does not name a reproduction record as its check' ;;
      *) printf 'the criterion text does not name a CI or macOS job run as its check' ;;
    esac
    return 0
  fi
  if [ "$kind" = "reproduction" ]; then
    root="$("$recorder" --project-root-of "${STORY_FILE%/*}" 2>/dev/null)" || root=""
    if [ -z "$root" ]; then
      printf 'no project above the story folder holds a .gaia directory'
      return 0
    fi
    file="$(jq -r '.file' "$_WORKDIR/ev-entry.json")"
    now=""
    if [ -f "$root/$file" ] && [ ! -L "$root/$file" ]; then
      now="$("$recorder" --sha256-of "$root/$file" 2>/dev/null)" || now=""
    fi
    if [ -z "$now" ]; then
      printf 'the reproduction file %s cannot be read' "$file"
    elif [ "$now" != "$(jq -r '.sha256' "$_WORKDIR/ev-entry.json")" ]; then
      printf 'the reproduction file %s no longer has the recorded sha256' "$file"
    fi
    return 0
  fi
  # A CI run of a pull request ran on its head commit; the merged commit is
  # bound to it by the pull request's merge commit.
  if [ -z "$_repo_top" ]; then
    printf 'the reviewed tree is not in a git repository'
    return 0
  fi
  head="$(GIT_NO_LAZY_FETCH=1 GIT_OPTIONAL_LOCKS=0 git -C "$_repo_top" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || {
    printf 'the commit under review cannot be read'
    return 0
  }
  if [ "$(jq -r '.pr_merge_commit_sha' "$_WORKDIR/ev-entry.json")" != "$head" ]; then
    printf 'the merge commit %s of pull request %s is not the commit under review %s: a CI run counts only in a review of the merged commit' \
      "$(jq -r '.pr_merge_commit_sha' "$_WORKDIR/ev-entry.json")" "$(jq -r '.pull_request' "$_WORKDIR/ev-entry.json")" "$head"
  fi
}

printf '[]\n' > "$_EV_COVERED"
: > "$_EV_COUNTS"
_ev_count=0
if [ "$_HAS_MAP" -eq 1 ]; then
  jq '[.entries[] | select(has("evidence")) | {ac, evidence}] | unique' "$_MAP_JSON" > "$_EV_ENTRIES"
  _ev_count="$(jq 'length' "$_EV_ENTRIES")"
fi
if [ "$_ev_count" -gt 0 ]; then
  : > "$_WORKDIR/ev-checked"
  _i=0
  while [ "$_i" -lt "$_ev_count" ]; do
    _ev_ac="$(jq -r --argjson i "$_i" '.[$i].ac' "$_EV_ENTRIES")"
    _ev_id="$(jq -r --argjson i "$_i" '.[$i].evidence' "$_EV_ENTRIES")"
    : > "$_WORKDIR/ev-entry.json"
    if jq -e -n --arg ac "$_ev_ac" --slurpfile acs "$_WORKDIR/map-acs" '$acs | any(. == $ac)' > /dev/null; then
      _problem="$(_evidence_problem "$_ev_id" "$_ev_ac")"
    else
      _problem="the story has no such AC"
    fi
    [ -s "$_WORKDIR/ev-entry.json" ] || printf 'null\n' > "$_WORKDIR/ev-entry.json"
    jq -c -n --arg ac "$_ev_ac" --arg id "$_ev_id" --arg p "$_problem" \
      --slurpfile rec "$_WORKDIR/ev-entry.json" \
      '{ac: $ac, evidence: $id, problem: $p, record: $rec[0]}' >> "$_WORKDIR/ev-checked"
    _i=$((_i + 1))
  done
  jq -s '[.[] | select(.problem == "")
    | {ac, source: "evidence", evidence: .evidence, kind: .record.kind}
      + (.record | del(.id, .ac, .kind, .digest))]' "$_WORKDIR/ev-checked" > "$_EV_COVERED"
  jq -r '.[] | .ac' "$_EV_COVERED" > "$_EV_COUNTS"
  jq -c 'select(.problem != "")
    | {rule: "ac-coverage-map", severity: "critical", blocking: true,
       message: ("test-ac-map.json entry does not match: AC \(.ac), evidence \(.evidence): " + .problem)}' \
    "$_WORKDIR/ev-checked" > "$_WORKDIR/ev-findings"
  if [ -s "$_WORKDIR/ev-findings" ]; then
    cat "$_WORKDIR/ev-findings" >> "$_FINDINGS"
    _has_blocking_finding=1
  fi
fi

# Build the attribution regex for the story key (ERE).
# A story key is attributed when it is preceded by start or non-alphanumeric
# and followed by end or a non-digit.
_key_re="$(printf '%s' "$STORY_KEY" | sed 's/[][\.^$*+?(){}|/]/\\&/g')"
_attr_re="(^|[^[:alnum:]])${_key_re}([^0-9]|$)"

# Phase 2: single awk pass — attribution check, primary + fallback matching,
# and unattributed NDJSON emission.  Reads the patterns file first (ARGV[1]),
# then the confirmed map entries (ARGV[2]) and the confirmed entries with a ref
# (ARGV[3]), then all test pairs (ARGV[4]).
: > "$_NDJSON_UNATTR"

awk -F '\t' \
    -v attr_re="$_attr_re" \
    -v sw_str="$_STOPWORDS_LIST" \
    -v unattr_file="$_NDJSON_UNATTR" \
'
# --- Stopwords table (single source, shared with the shell) ---
BEGIN {
  _swn = split(sw_str, _sw, " ")
  for (_i = 1; _i <= _swn; _i++) stopwords[_sw[_i]] = 1
}

# --- Helper: JSON-escape a string (backslash, double quote, control chars) ---
function json_esc(s) {
  gsub(/\\/, "\\\\", s)
  gsub(/"/, "\\\"", s)
  gsub(/\t/, "\\t", s)
  gsub(/\n/, "\\n", s)
  gsub(/\r/, "\\r", s)
  return s
}

# --- Helper: normalize an identifier (camelCase split, lowercase, _ - to space, strip stopwords) ---
# Uses gsub and substr-chunk building to avoid O(len^2) char-by-char concatenation.
function norm_ident(s,    out, i, n, start, ch, prev_lower, _words) {
  # Replace _ and - with space (gsub is O(n))
  gsub(/[_-]/, " ", s)
  # CamelCase split: insert space before uppercase preceded by lowercase.
  # Build result from substrings between transition points.
  n = length(s)
  out = ""
  start = 1
  prev_lower = 0
  for (i = 1; i <= n; i++) {
    ch = substr(s, i, 1)
    if (prev_lower && ch ~ /[A-Z]/) {
      out = out substr(s, start, i - start) " "
      start = i
    }
    prev_lower = (ch ~ /[a-z]/)
  }
  out = out substr(s, start)
  # Lowercase
  out = tolower(out)
  # Collapse spaces, strip leading/trailing
  gsub(/  +/, " ", out)
  gsub(/^ +| +$/, "", out)
  # Remove stopwords
  n = split(out, _words, " ")
  out = ""
  for (i = 1; i <= n; i++) {
    if (!(_words[i] in stopwords)) {
      out = (out == "" ? _words[i] : out " " _words[i])
    }
  }
  return out
}

# --- Helper: check if a phrase (space-separated words) has a consecutive
#     word-pair match in a normalized identifier ---
function phrase_match(phrase, nident,    n, _pw, i, pair_re) {
  n = split(phrase, _pw, " ")
  for (i = 2; i <= n; i++) {
    pair_re = _pw[i-1] "[^a-zA-Z0-9]+" _pw[i]
    if (match(nident, pair_re)) return 1
  }
  return 0
}

# --- Helper: boundary rejection check ---
# After matching an AC id regex in string s, verify the match is not at a
# position where a longer AC id actually starts. Returns 1 to reject.
# Checks (a) the id-like continuation pattern [-_][0-9] and (b) known
# exclusion suffixes from longer story AC ids.
function boundary_reject(s, a_idx,    id_start, after_pos, after_text, suf_n, _suf, i, _c1, _c2, _nsuf, _nafter) {
  # The AC id always starts with "A". If the match region starts with "A",
  # the leading anchor was ^ (zero-width); otherwise the leading anchor
  # consumed one character.
  if (substr(s, RSTART, 1) == "A") {
    id_start = RSTART
  } else {
    id_start = RSTART + 1
  }
  after_pos = id_start + ac_id_len[a_idx]
  after_text = substr(s, after_pos)

  # (a) Reject if the text after the id starts with [-_] followed by a digit.
  #     Character tests, not match(): match() would overwrite RSTART, which
  #     the caller uses to advance past a rejected occurrence.
  _c1 = substr(after_text, 1, 1)
  _c2 = substr(after_text, 2, 1)
  if ((_c1 == "-" || _c1 == "_") && _c2 ~ /^[0-9]$/) return 1

  # (b) Reject if the text after the id starts with a known suffix from a
  #     longer story AC id (e.g. AC1 with suffix "-extra" from AC1-extra).
  #     "-" and "_" are equivalent on both sides, as in the primary match.
  if (ac_excl[a_idx] != "") {
    _nafter = after_text
    gsub(/_/, "-", _nafter)
    suf_n = split(ac_excl[a_idx], _suf, "|")
    for (i = 1; i <= suf_n; i++) {
      _nsuf = _suf[i]
      gsub(/_/, "-", _nsuf)
      if (index(_nafter, _nsuf) == 1) return 1
    }
  }

  return 0
}

# --- Helper: match AC id regex scanning all occurrences in s ---
# Tries match() from successive positions; a boundary-rejected occurrence
# is skipped and the search continues. Returns 1 when any occurrence
# passes boundary_reject, 0 when none does.
function match_boundary(s, a_idx,    _tail) {
  _tail = s
  while (match(_tail, ac_res[a_idx])) {
    if (!boundary_reject(_tail, a_idx)) return 1
    # Advance one character past the start of the rejected match
    if (RSTART >= length(_tail)) break
    _tail = substr(_tail, RSTART + 1)
  }
  return 0
}

# Phase 1: read patterns file (first file argument)
FILENAME == ARGV[1] {
  ac_count++
  ac_ids[ac_count] = $1
  ac_res[ac_count] = $2   # primary regex
  ac_fb[ac_count] = $3    # fallback possible (0/1)
  ac_edge[ac_count] = $4  # is_edge (0/1)
  ac_gw[ac_count] = $5    # given words
  ac_ww[ac_count] = $6    # when words
  ac_tw[ac_count] = $7    # then words
  ac_excl[ac_count] = $8  # exclusion suffixes (pipe-separated)
  ac_id_len[ac_count] = length($1)
  prim_count[ac_count] = 0
  fb_count[ac_count] = 0
  next
}

# Confirmed map entries (second file argument): ac_id, then the pair line
FILENAME == ARGV[2] {
  _pair = substr($0, length($1) + 2)
  mapped[_pair] = 1
  mapped_ac[$1, _pair] = 1
  next
}

# Confirmed entries with a ref (third file argument), in the same form. Their
# files need not be in the reviewed tree, so they are counted at the end.
FILENAME == ARGV[3] {
  ref_ac[$1, substr($0, length($1) + 2)] = $1
  next
}

# Phase 2: read ALL test pairs (fourth file argument)
{
  tf = $1
  ident = $2
  if (tf == "") next

  # Attribution check: story key bounded by non-alnum start and non-digit end,
  # or listed in the map. A map entry counts only for the AC it names; the AC
  # matching below stays reserved for pairs that carry the story key.
  keyed = (match(tf, attr_re) || match(ident, attr_re))
  if (keyed || ($0 in mapped)) {
    # Attributed pair — match against AC patterns
    nident_done = 0
    nident = ""

    for (a = 1; a <= ac_count; a++) {
      # Primary match: test path and identifier against AC regex.
      # match_boundary scans all occurrences in the string; a
      # boundary-rejected occurrence (longer-id prefix) is skipped and
      # the search continues so an independent occurrence elsewhere in
      # the same name still credits the shorter AC.
      _matched_a = 0
      if (keyed && match_boundary(tf, a)) {
        _matched_a = 1
      }
      if (keyed && !_matched_a && match_boundary(ident, a)) {
        _matched_a = 1
      }
      # Not matched by its name: the map may list it, counted once per AC.
      if (!_matched_a && ((ac_ids[a], $0) in mapped_ac)) {
        _matched_a = 1
        delete mapped_ac[ac_ids[a], $0]
      }
      if (_matched_a) {
        prim_count[a]++
        # The same test named at a commit is not counted again.
        delete ref_ac[ac_ids[a], $0]
      } else if (keyed && ac_fb[a] == "1" && prim_count[a] == 0) {
        # Fallback: only if no primary match yet
        if (!nident_done) {
          nident = norm_ident(ident)
          nident_done = 1
        }
        if (phrase_match(ac_gw[a], nident) &&
            phrase_match(ac_ww[a], nident) &&
            phrase_match(ac_tw[a], nident)) {
          fb_count[a]++
        }
      }
    }
  } else {
    # Unattributed pair — emit NDJSON directly (no per-pair jq subprocess)
    printf "{\"file\":\"%s\",\"identifier\":\"%s\"}\n", json_esc(tf), json_esc(ident) > unattr_file
  }
}

END {
  for (_key in ref_ac) ref_count[ref_ac[_key]]++
  for (a = 1; a <= ac_count; a++) {
    prim_count[a] += ref_count[ac_ids[a]]
    print ac_ids[a] "\t" prim_count[a] "\t" fb_count[a] "\t" ac_edge[a]
  }
}
' "$_PATTERNS_FINAL" "$_MAP_PAIRS" "$_REF_PAIRS" "$_TEST_PAIRS" > "$_MATCH_OUT"

# Each counted evidence entry is one more primary match of its AC.
if [ -s "$_EV_COUNTS" ]; then
  awk -F '\t' -v OFS='\t' '
    FILENAME == ARGV[1] { ev[$1]++; next }
    { $2 += ev[$1]; print }' "$_EV_COUNTS" "$_MATCH_OUT" > "$_MATCH_OUT.ev"
  mv -f "$_MATCH_OUT.ev" "$_MATCH_OUT"
fi

# Phase 3: read awk output and write results/findings.
# is_edge is carried in the awk output — no re-read of _AC_LIST needed.
while IFS="$(printf '\t')" read -r _mid _mpc _mfc _mis_edge; do
  [ -n "$_mid" ] || continue

  if [ "$_mpc" -gt 0 ]; then
    # MET
    printf '%s\t%s\t%s\t%s\n' "$_mid" "true" "$_mpc" "MET" >> "$_AC_RESULTS"
  elif [ "$_mfc" -gt 0 ]; then
    # PARTIALLY MET
    printf '%s\t%s\t%s\t%s\n' "$_mid" "true" "$_mfc" "PARTIALLY MET" >> "$_AC_RESULTS"
    jq -nc --arg id "$_mid" --argjson cnt "$_mfc" \
      '{"rule": ("ac-partial-" + $id), "severity": "warning", "blocking": false, "message": ("AC " + $id + " is PARTIALLY MET via fallback matching: " + ($cnt | tostring) + " tests")}' \
      >> "$_FINDINGS"
  else
    # NOT MET
    _any_not_met=1
    printf '%s\t%s\t%s\t%s\n' "$_mid" "false" "0" "NOT MET" >> "$_AC_RESULTS"
    if [ "$_mis_edge" -eq 1 ]; then
      jq -nc --arg id "$_mid" \
        '{"rule": ("ac-coverage-" + $id), "severity": "warning", "blocking": false, "message": ("Edge-case AC " + $id + " is NOT MET: 0 matching tests")}' \
        >> "$_FINDINGS"
    else
      _sev="warning"
      if [ "$PRIORITY" = "P0" ]; then
        _sev="critical"
      fi
      jq -nc --arg id "$_mid" --arg sev "$_sev" \
        '{"rule": ("ac-coverage-" + $id), "severity": $sev, "blocking": true, "message": ("Primary AC " + $id + " is NOT MET: 0 matching tests")}' \
        >> "$_FINDINGS"
    fi
  fi
done < "$_MATCH_OUT"

# ---------------------------------------------------------------------------
# Aggregate status and special-case findings
# ---------------------------------------------------------------------------

# Count valid (non-malformed) ACs for the all-skipped check
_valid_ac_count=0
while IFS= read -r _; do
  _valid_ac_count=$((_valid_ac_count + 1))
done < "$_AC_LIST"

if [ "$AC_COUNT" -eq 0 ]; then
  _status="failed"
  jq -nc '{"rule": "ac-coverage-empty", "severity": "critical", "blocking": true, "message": "No acceptance criteria found in story"}' >> "$_FINDINGS"
elif [ "$_valid_ac_count" -eq 0 ] && [ "$_malformed_count" -gt 0 ]; then
  # All ACs were malformed (failed id validation) — treat as all-malformed
  _status="failed"
  jq -nc '{"rule": "ac-coverage-all-malformed", "severity": "critical", "blocking": true, "message": "All acceptance criteria are malformed (no Given/When/Then structure or invalid AC id)"}' >> "$_FINDINGS"
elif [ "$_all_skipped" -eq 1 ] && [ "$_valid_ac_count" -gt 0 ]; then
  _status="failed"
  jq -nc '{"rule": "ac-coverage-all-malformed", "severity": "critical", "blocking": true, "message": "All acceptance criteria are malformed (no Given/When/Then structure)"}' >> "$_FINDINGS"
elif [ "$_any_not_met" -eq 1 ]; then
  _status="failed"
elif [ "$_has_blocking_finding" -eq 1 ]; then
  # A blocking finding was emitted (truncation, duplicate, or malformed-with-GWT)
  # even though no AC is NOT MET. The check must be failed so the resolver sees
  # the blocking finding and returns REQUEST_CHANGES.
  _status="failed"
else
  _status="passed"
fi

# ---------------------------------------------------------------------------
# Build JSON output via NDJSON temp files + jq -s (no large argv payloads)
# ---------------------------------------------------------------------------

# Build ac_results NDJSON from TSV
while IFS="$(printf '\t')" read -r ac_id matched test_count status; do
  [ -n "$ac_id" ] || continue
  _matched_bool="false"
  if [ "$matched" = "true" ]; then _matched_bool="true"; fi
  if [ "$status" = "skipped" ]; then
    jq -nc --arg id "$ac_id" --argjson tc "$test_count" --arg st "$status" \
      '{"ac_id": $id, "matched": false, "test_count": $tc, "status": $st, "skip_reason": "No Given/When/Then structure"}' \
      >> "$_NDJSON_AC"
  else
    jq -nc --arg id "$ac_id" --argjson m "$_matched_bool" --argjson tc "$test_count" --arg st "$status" \
      '{"ac_id": $id, "matched": $m, "test_count": $tc, "status": $st}' \
      >> "$_NDJSON_AC"
  fi
done < "$_AC_RESULTS"

# Findings NDJSON already written to $_FINDINGS by the per-AC loop (via jq -nc)
# Copy to the NDJSON temp file
if [ -s "$_FINDINGS" ]; then
  cat "$_FINDINGS" >> "$_NDJSON_FINDINGS"
fi

# Unattributed NDJSON already written by the awk pass to $_NDJSON_UNATTR

# Ensure NDJSON files exist (may be empty)
[ -f "$_NDJSON_AC" ] || : > "$_NDJSON_AC"
[ -f "$_NDJSON_FINDINGS" ] || : > "$_NDJSON_FINDINGS"
[ -f "$_NDJSON_UNATTR" ] || : > "$_NDJSON_UNATTR"

# Assemble and sort the final check object using --slurpfile.
# Empty NDJSON files produce empty arrays via jq -s.
# No fallback: a corrupt NDJSON stream must fail the script (exit non-zero)
# so the collector writes an errored check and the resolver returns BLOCKED.
_ac_arr="$(jq -s '.' "$_NDJSON_AC")"
_find_arr="$(jq -s '.' "$_NDJSON_FINDINGS")"
_unattr_arr="$(jq -s '.' "$_NDJSON_UNATTR")"

# Write arrays to temp files for --slurpfile (avoids large argv)
_tmp_ac_arr="$_WORKDIR/ac-arr"
_tmp_find_arr="$_WORKDIR/find-arr"
_tmp_unattr_arr="$_WORKDIR/unattr-arr"

printf '%s' "$_ac_arr" > "$_tmp_ac_arr"
printf '%s' "$_find_arr" > "$_tmp_find_arr"
printf '%s' "$_unattr_arr" > "$_tmp_unattr_arr"

# Tests counted from the integration branch are listed with their source; the
# key is absent when there are none.
[ -s "$_REF_COVERED" ] || printf '[]\n' > "$_REF_COVERED"

# Build stacks JSON array when several stacks were given.
_stacks_json="null"
if [ "$_STACKS_COUNT" -gt 1 ]; then
  _stacks_json="$(printf '%s\n' "$_STACKS" | jq -R '.' | jq -s '.')"
fi

jq -n \
  --arg status "$_status" \
  --argjson stacks_val "$_stacks_json" \
  --slurpfile from_branch "$_REF_COVERED" \
  --slurpfile evidence "$_EV_COVERED" \
  --slurpfile findings "$_tmp_find_arr" \
  --slurpfile ac_results "$_tmp_ac_arr" \
  --slurpfile unattributed "$_tmp_unattr_arr" \
  '{
    name: "ac-coverage",
    status: $status,
    findings: ($findings[0] | sort_by(.rule, .severity)),
    ac_results: ($ac_results[0] | sort_by(.ac_id)
      | map(.ac_id as $id
        | ([$evidence[0][] | select(.ac == $id) | del(.ac)]) as $ev
        | if $ev == [] then . else .evidence = $ev end)),
    unattributed_tests: ($unattributed[0] | sort_by(.file, .identifier))
  }
  | if $stacks_val != null then .stacks = $stacks_val else . end
  | if $from_branch[0] == [] then . else .integration_branch_tests = $from_branch[0] end'

exit 0
