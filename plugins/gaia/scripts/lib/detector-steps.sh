#!/usr/bin/env bash
# detector-steps.sh — shared frame for source scanners that print one check.
#
# A scanner runs several steps (rules, loaders), most of them awk programs. The
# one rule of this file: a step counts as run only when it proved it. Every step
# first has to find its own built-in sample, exactly, and then has to end with
# exit 0 for every file and say that it saw the last line of that file. Steps
# due and steps proved are counted, and only when both are equal is the check
# `passed` or `failed`. In every other case it is `errored`, with an
# error_reason that names the step or the file, the findings so far are kept,
# and the exit code is 2. That covers a program that stops, one that misses a
# match, and one that prints nothing and exits 0.
#
# The same holds for the files. Each file is read once, into a copy that is
# compared with it, and every rule reads the copy. A file that is gone, may not
# be read or changes meanwhile is named and makes the check `errored`. What a
# folder holds and is not read on purpose is named by a finding `not-scanned`,
# so that the check is not `passed`: a link that leads out of the folder or to
# nothing, and a pipe or a device with the name of a source file.
#
# The check itself is written by bash alone, so a broken awk can be reported.
# A scanner that ends early still prints one errored check.
#
# Sourceable, sets no shell options. bash 3.2 compatible. Needs LC_ALL=C.
#
# Usage:
#   detector_begin <check name> <category> <severity>     DETECTOR_DIR is a folder
#                                                         of its own, removed at the
#                                                         end; the severity is that
#                                                         of a not-scanned finding
#   DETECTOR_NAMES=('*.ts' ...)                           which files of a folder
#   detector_add_list <file>; detector_add_path <path>    what to read
#   detector_add_rule <step> <rule> <message> <command> [argument]  < sample
#   detector_scan <command>                               every rule, every file;
#                                                         the command sets SEVERITY
#                                                         for a file
#   detector_finish                                       prints the check, exits
#
# A rule command reads the file on stdin through detector_awk and prints one row
# for each finding: the line number, or the line number, a tab and a message.
#
# In a sample every line begins with one character: how many rows the rule has
# to print for it. `-` stands for none and `+` for one.

_DS_DUE=0
_DS_PROVED=0
_DS_REASONS=""
_DS_NAMED=0
_DS_FINDINGS=0
_DS_PRINTED=0
DETECTOR_DIR=""
DETECTOR_LAST=""
DETECTOR_NAMES=()
DETECTOR_FILES=()
# What a path that does not exist is: an `error`, or a `note` in the findings.
DETECTOR_GONE=error
_DS_SEEN=()
_DS_FIND_PROVED=""
# The real paths of the folders read, and the links in them to other folders
# with the real path behind each.
_DS_ROOTS=()
_DS_LINKS=()
_DS_LINK_TARGETS=()
_DS_STEP=()
_DS_RULE=()
_DS_MESSAGE=()
_DS_COMMAND=()
_DS_ARGUMENT=()
# Reasons beyond this number are counted, not written out.
_DS_MAX_REASONS=20

# detector_json_text <text> — set JSON_TEXT to the text as it stands between the
# quotes of a JSON string.
detector_json_text() {
  local text="$1" char i
  case "$text" in
    *[\"\\[:cntrl:]]*) ;;
    *) JSON_TEXT="$text"; return 0 ;;
  esac
  JSON_TEXT=""
  for ((i = 0; i < ${#text}; i++)); do
    char="${text:$i:1}"
    case "$char" in
      '"') JSON_TEXT="$JSON_TEXT"'\"' ;;
      '\') JSON_TEXT="$JSON_TEXT"'\\' ;;
      [[:cntrl:]])
        printf -v char '\\u%04x' "'$char"
        JSON_TEXT="$JSON_TEXT$char" ;;
      *) JSON_TEXT="$JSON_TEXT$char" ;;
    esac
  done
}

# detector_error <reason> — something due was not done.
detector_error() {
  _DS_DUE=$((_DS_DUE + 1))
  _DS_NAMED=$((_DS_NAMED + 1))
  [ "$_DS_NAMED" -le "$_DS_MAX_REASONS" ] || return 0
  _DS_REASONS="${_DS_REASONS:+$_DS_REASONS; }$1"
}

detector_due() { _DS_DUE=$((_DS_DUE + ${1:-1})); }
detector_done() { _DS_PROVED=$((_DS_PROVED + 1)); }

# detector_finding <file> <line> <severity> <rule> <message>
detector_finding() {
  local file message
  detector_json_text "$1"; file="$JSON_TEXT"
  detector_json_text "$5"; message="$JSON_TEXT"
  detector_json_text "$4"
  [ "$_DS_FINDINGS" -eq 0 ] || printf ',' >> "$DETECTOR_DIR/findings"
  printf '{"file":"%s","line":%s,"severity":"%s","rule":"%s","message":"%s","blocking":false,"category":"%s"}' \
    "$file" "$2" "$3" "$JSON_TEXT" "$message" "$_DS_CATEGORY" >> "$DETECTOR_DIR/findings"
  _DS_FINDINGS=$((_DS_FINDINGS + 1))
}

# detector_run <step> <input file> <command...> — run one step; its rows are in
# DETECTOR_ROWS. Returns 1 and records the reason when the step did not end well.
detector_run() {
  local step="$1" input="$2" rc=0
  shift 2
  DETECTOR_ROWS="$DETECTOR_DIR/rows"
  "$@" < "$input" > "$DETECTOR_ROWS" || rc=$?
  [ "$rc" -ne 0 ] || return 0
  detector_error "$step could not run on ${_DS_INPUT_NAME:-$input}: exit $rc"
  return 1
}

# detector_awk <program> [awk options] — awk for a rule. It prints the row END
# when it sees the line that stands behind the last one of the file.
detector_awk() {
  local program="$1"
  shift
  awk -v last="$DETECTOR_LAST" "$@" '$0 == last { print "END"; next }
'"$program"
}

# detector_prove <step> <expected rows> <command...> — the sample is on stdin.
# Returns 1 when the step does not print exactly the expected rows.
detector_prove() {
  local step="$1" expected="$2" rc=0
  shift 2
  detector_due
  cat > "$DETECTOR_DIR/sample"
  _DS_INPUT_NAME="its built-in sample"
  detector_run "$step" "$DETECTOR_DIR/sample" "$@" || rc=1
  _DS_INPUT_NAME=""
  [ "$rc" -eq 0 ] || return 1
  if [ "$(cat "$DETECTOR_ROWS")" != "$expected" ]; then
    detector_error "$step did not find its built-in sample"
    return 1
  fi
  detector_done
}

# detector_prove_rule <step> <command...> — the marked sample is on stdin.
detector_prove_rule() {
  local step="$1" line number=0 count sample="" expected=""
  shift
  while IFS= read -r line; do
    number=$((number + 1))
    sample="$sample${line#?}"$'\n'
    case "$line" in
      -*) count=0 ;;
      +*) count=1 ;;
      *) count="${line%"${line#?}"}" ;;
    esac
    while [ "$count" -gt 0 ]; do
      expected="$expected$number"$'\n'
      count=$((count - 1))
    done
  done
  detector_prove "$step" "${expected}END" _detector_row_numbers "$@" <<< "$sample$DETECTOR_LAST"
}

# Only the line numbers of a rule's rows, and END behind them for each END,
# without hiding its exit code.
_detector_row_numbers() {
  local number rest ends=""
  "$@" > "$DETECTOR_DIR/sample-rows" || return $?
  while IFS=$'\t' read -r number rest; do
    if [ "$number" = END ]; then
      ends="${ends}END"
    else
      printf '%s\n' "$number"
    fi
  done < "$DETECTOR_DIR/sample-rows"
  printf '%s\n' "$ends"
}

# detector_add_rule <step> <rule> <message> <command> [argument] — the marked
# sample is on stdin. A row without a message of its own gets <message>. A rule
# that does not find its sample is left out: its step stays unproved.
detector_add_rule() {
  detector_prove_rule "$1" "$4" ${5+"$5"} || return 0
  _DS_STEP+=("$1")
  _DS_RULE+=("$2")
  _DS_MESSAGE+=("$3")
  _DS_COMMAND+=("$4")
  _DS_ARGUMENT+=("${5-}")
}

# ---------- the files to be read ----------

# _detector_note <path> <reason> — not read on purpose, but never left unsaid.
_detector_note() {
  detector_finding "$1" 0 "$_DS_NOTE_SEVERITY" not-scanned "not scanned: $2"
}

# _detector_add_file <path> — add a file once. Only bash looks for it, in a
# short list for each hash of the name, so no tool can lose a file here.
_detector_add_file() {
  local file="$1" length="${#1}" hash=0 i code
  for ((i = length > 24 ? length - 24 : 0; i < length; i++)); do
    printf -v code '%d' "'${file:$i:1}"
    hash=$(((hash * 31 + code) & 4095))
  done
  for i in ${_DS_SEEN[$hash]:-}; do
    [ "${DETECTOR_FILES[$i]}" != "$file" ] || return 0
  done
  _DS_SEEN[$hash]="${_DS_SEEN[$hash]:-} ${#DETECTOR_FILES[@]}"
  DETECTOR_FILES+=("$file")
}

# _detector_plain <path> — set PLAIN to a form that no command takes for an
# option.
_detector_plain() {
  case "$1" in
    /*) PLAIN="$1" ;;
    *) PLAIN="./$1" ;;
  esac
}

# _detector_real_folder <folder> — set REAL_FOLDER to its path without links.
_detector_real_folder() {
  _detector_plain "$1"
  REAL_FOLDER="$(CDPATH='' cd -P "$PLAIN" 2>/dev/null && pwd -P && printf x)" || return 1
  REAL_FOLDER="${REAL_FOLDER%$'\n'x}"
}

_detector_has_name() {
  local name="${1##*/}" pattern
  for pattern in "${DETECTOR_NAMES[@]}"; do
    # shellcheck disable=SC2254  # the pattern is meant as one
    case "$name" in $pattern) return 0 ;; esac
  done
  return 1
}

# _detector_find <folder> — all links below the folder, and everything but
# folders that has one of the names, each with a NUL behind it.
_detector_find() {
  local name names=()
  for name in "${DETECTOR_NAMES[@]}"; do
    [ "${#names[@]}" -eq 0 ] || names+=(-o)
    names+=(-name "$name")
  done
  # -H: the folder itself may be a link.
  find -H "$1" \( -type l -o \( "${names[@]}" \) ! -type d \) -print0 \
    > "$DETECTOR_DIR/found" 2> "$DETECTOR_DIR/find-errors"
}

# find has to find a file and a link of our own first.
_detector_prove_find() {
  local folder="$DETECTOR_DIR/sample folder" entry found=""
  detector_due
  mkdir -p "$folder/in"
  : > "$folder/in/${DETECTOR_NAMES[0]/\*/a}"
  : > "$folder/in/other"
  ln -s other "$folder/in/link"
  _detector_find "$folder" || { detector_error "find could not run on its built-in sample"; return 0; }
  while IFS= read -r -d '' entry; do
    case "$entry" in
      "$folder/in/link") found="${found}l" ;;
      "$folder/in/${DETECTOR_NAMES[0]/\*/a}") found="${found}f" ;;
      *) found="$found?" ;;
    esac
  done < "$DETECTOR_DIR/found"
  case "$found" in
    lf|fl) detector_done ;;
    *) detector_error "find did not find its built-in sample" ;;
  esac
}

_detector_add_folder() {
  local folder="$1" entry said
  if [ -z "$_DS_FIND_PROVED" ]; then
    _DS_FIND_PROVED=tried
    _detector_prove_find
  fi
  _detector_real_folder "$folder" || { detector_error "folder $folder cannot be entered"; return 0; }
  _DS_ROOTS+=("${REAL_FOLDER%/}/")
  _detector_plain "$folder"
  _detector_find "$PLAIN" || {
    said="$(cat "$DETECTOR_DIR/find-errors")"
    detector_error "folder $folder could not be read completely: ${said//$'\n'/, }"
  }
  while IFS= read -r -d '' entry; do
    [ "$PLAIN" = "$folder" ] || entry="${entry#./}"
    if [ ! -L "$entry" ]; then
      if [ -f "$entry" ]; then
        _detector_add_file "$entry"
      elif [ -e "$entry" ]; then
        _detector_note "$entry" "it is neither a file nor a folder"
      else
        detector_error "file $entry is gone"
      fi
    elif [ -d "$entry" ]; then
      if ! _detector_real_folder "$entry"; then
        detector_error "folder $entry cannot be entered"
      else
        _DS_LINKS+=("$entry")
        _DS_LINK_TARGETS+=("${REAL_FOLDER%/}/")
      fi
    elif _detector_has_name "$entry"; then
      if [ -f "$entry" ]; then
        _detector_add_file "$entry"
      else
        _detector_note "$entry" "the link leads to no file that can be read"
      fi
    fi
  done < "$DETECTOR_DIR/found"
}

# What lies in a folder that is read is read there, without the way over a link.
# A link to any other folder is named, once all paths are known.
_detector_note_links() {
  local i root
  for ((i = 0; i < ${#_DS_LINKS[@]}; i++)); do
    for root in "${_DS_ROOTS[@]}"; do
      case "${_DS_LINK_TARGETS[$i]}" in "$root"*) continue 2 ;; esac
    done
    _detector_note "${_DS_LINKS[$i]}" "the link leads to a folder that is not among the paths; give that folder as a path of its own"
  done
}

# _detector_shut_above <path> — true when a folder above may not be entered, so
# that nobody can say whether the path exists.
_detector_shut_above() {
  local path="$1"
  while :; do
    case "$path" in
      */*) path="${path%/*}" ;;
      *) return 1 ;;
    esac
    [ -n "$path" ] || return 1
    [ ! -d "$path" ] || [ -x "$path" ] || return 0
  done
}

# detector_add_path <path> — a file, or a folder with all its source files.
detector_add_path() {
  local path="$1"
  if [ -d "$path" ]; then
    _detector_add_folder "$path"
  elif [ -f "$path" ]; then
    _detector_add_file "$path"
  elif [ -e "$path" ]; then
    detector_error "path $path is neither a file nor a folder"
  elif _detector_shut_above "$path"; then
    detector_error "path $path cannot be read"
  elif [ "$DETECTOR_GONE" = note ]; then
    _detector_note "$path" "the path does not exist"
  else
    detector_error "path $path does not exist"
  fi
}

# detector_add_list <file> — one path on each line.
detector_add_list() {
  local line
  if ! { cat < "$1" > "$DETECTOR_DIR/list"; } 2>/dev/null || ! cmp -s - "$DETECTOR_DIR/list" < "$1"; then
    detector_error "file list $1 cannot be read"
    return 0
  fi
  while IFS= read -r line || [ -n "$line" ]; do
    [ -z "$line" ] || detector_add_path "$line"
  done < "$DETECTOR_DIR/list"
}

# ---------- the scan ----------

# cmp has to see a difference, and tr has to keep all but the NUL.
_detector_prove_reading() {
  local folder="$DETECTOR_DIR"
  detector_due
  printf 'a\000b\n' > "$folder/sample"
  printf 'a\000c\n' > "$folder/other"
  if cmp -s - "$folder/other" < "$folder/sample" || ! cmp -s - "$folder/sample" < "$folder/sample"; then
    detector_error "cmp did not compare its built-in sample"
  elif [ "$(tr '\000' '\001' < "$folder/sample")" != $'a\001b' ]; then
    detector_error "tr did not read its built-in sample"
  else
    detector_done
  fi
}

# _detector_copy <file> — read the file once; the rules read $DETECTOR_DIR/text.
# It ends with a line of our own. Some awks end a line at a NUL, so it is
# replaced by another character that no rule looks for.
_detector_copy() {
  local file="$1" copy="$DETECTOR_DIR/copy" text="$DETECTOR_DIR/text"
  if [ ! -f "$file" ]; then
    detector_error "file $file is gone"
  elif ! { cat < "$file" > "$copy"; } 2>/dev/null; then
    detector_error "file $file cannot be read"
  elif ! { cmp -s - "$copy" < "$file"; } 2>/dev/null; then
    detector_error "file $file changed while it was read"
  elif ! tr '\000' '\001' < "$copy" > "$text" || ! printf '\n%s\n' "$DETECTOR_LAST" >> "$text"; then
    detector_error "no copy of file $file could be written"
  else
    return 0
  fi
  return 1
}

# _detector_run_rule <number> <file> — one rule on the copy of the file.
_detector_run_rule() {
  local step="${_DS_STEP[$1]}" file="$2" number message ends=0
  _DS_INPUT_NAME="$file"
  detector_run "$step" "$DETECTOR_DIR/text" "${_DS_COMMAND[$1]}" "${_DS_ARGUMENT[$1]}" || return 0
  while IFS=$'\t' read -r number message; do
    case "$number" in
      END) ends=$((ends + 1)) ;;
      ''|*[!0-9]*) detector_error "$step printed no line number for $file"; return 0 ;;
      *) detector_finding "$file" "$number" "$SEVERITY" "${_DS_RULE[$1]}" "${message:-${_DS_MESSAGE[$1]}}" ;;
    esac
  done < "$DETECTOR_ROWS"
  if [ "$ends" -eq 1 ]; then
    detector_done
  else
    detector_error "$step did not read $file to its end"
  fi
}

# detector_scan <command> — the command gets a file and sets SEVERITY. All that
# has to be done is counted before the first file is read.
detector_scan() {
  local file i
  _detector_note_links
  [ "${#DETECTOR_FILES[@]}" -gt 0 ] || return 0
  _detector_prove_reading
  detector_due $((${#DETECTOR_FILES[@]} * (1 + ${#_DS_RULE[@]})))
  for file in "${DETECTOR_FILES[@]}"; do
    _detector_copy "$file" || continue
    detector_done
    "$1" "$file"
    for ((i = 0; i < ${#_DS_RULE[@]}; i++)); do
      _detector_run_rule "$i" "$file"
    done
  done
}

_detector_print() {
  local status="$1" reason=""
  if [ "$status" = errored ]; then
    [ -n "$_DS_REASONS" ] \
      || _DS_REASONS="$((_DS_DUE - _DS_PROVED)) of $_DS_DUE steps were not done"
    [ "$_DS_NAMED" -le "$_DS_MAX_REASONS" ] \
      || _DS_REASONS="$_DS_REASONS; and $((_DS_NAMED - _DS_MAX_REASONS)) more"
    detector_json_text "$_DS_REASONS"
    reason="\"error_reason\":\"$JSON_TEXT\","
  fi
  _DS_PRINTED=1
  {
    printf '{"name":"%s","scope":"file","status":"%s",%s"findings":[' "$_DS_NAME" "$status" "$reason"
    if [ -n "$DETECTOR_DIR" ] && [ -f "$DETECTOR_DIR/findings" ]; then
      cat "$DETECTOR_DIR/findings"
    fi
    printf ']}\n'
  } >&8
}

_detector_on_exit() {
  local rc=$?
  if [ "$_DS_PRINTED" -eq 0 ]; then
    detector_error "the scan ended early: exit $rc"
    _detector_print errored
    rc=2
  fi
  [ -z "$DETECTOR_DIR" ] || rm -rf "$DETECTOR_DIR"
  exit "$rc"
}

# detector_begin <check name> <category> <severity of a not-scanned finding>
detector_begin() {
  _DS_NAME="$1"
  _DS_CATEGORY="$2"
  _DS_NOTE_SEVERITY="$3"
  # A step that is interrupted has its output in a file; the check goes here.
  exec 8>&1
  trap _detector_on_exit EXIT
  trap 'exit 129' HUP
  trap 'exit 130' INT
  trap 'exit 143' TERM
  DETECTOR_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gaia-$1.XXXXXX")"
  DETECTOR_LAST="end-of-file-${DETECTOR_DIR##*.}"
  : > "$DETECTOR_DIR/findings"
}

# detector_finish — print the check and end the scanner.
detector_finish() {
  if [ "$_DS_DUE" -ne "$_DS_PROVED" ]; then
    _detector_print errored
    exit 2
  fi
  if [ "$_DS_FINDINGS" -gt 0 ]; then
    _detector_print failed
  else
    _detector_print passed
  fi
  exit 0
}
