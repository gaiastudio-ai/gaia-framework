#!/usr/bin/env bash
# load-stack-persona.sh — GAIA shared review-skill script
#
# Resolves the project's primary stack and lazy-loads the matching reviewer
# persona file (from plugins/gaia/agents/) plus the matching memory sidecar.
# Runs in the parent context BEFORE fork dispatch — the fork tool allowlist
# stays `[Read, Grep, Glob, Bash]`.
#
# Stack resolution order (the first tier that gives an answer wins):
#   1. Explicit --stack <name> flag
#   2. The story's `stack:` frontmatter field (with --story-file)
#   3. resolve-config.sh `project.stack` field, when that script is on PATH
#      Tiers 1 to 3 also accept a language name such as `typescript` or `bash`.
#   4. The stack declared in project-config.yaml (`stacks[].language`,
#      e.g. typescript -> ts-dev), when every declared stack maps to the
#      same persona (ts-dev with an angular.json marker gives angular-dev).
#      Three cases give no answer here, so the file markers alone decide:
#        - Several different stacks: they map to different personas, or a
#          supported language stands next to an unsupported or missing one.
#          One note on stderr says so.
#        - No declared stack has a language with a persona (an unsupported
#          one such as rust, or no `language` at all). One note on stderr
#          names each such language or says that it is missing.
#        - The config cannot be read or is not valid YAML. One note on stderr
#          names the file and the problem. Without yq, only an unreadable file
#          and a `stacks:` value on the same line are noticed.
#   5. File markers in --project-root:
#        angular.json                 -> angular-dev
#        tsconfig.json or package.json -> ts-dev
#        pom.xml or build.gradle      -> java-dev
#        requirements.txt or pyproject.toml -> python-dev
#        go.mod                       -> go-dev
#        pubspec.yaml                 -> flutter-dev
#        sdkconfig / idf_component.yml / platformio.ini -> embedded-dev
#        CMakeLists.txt with FreeRTOS content           -> embedded-dev
#        Podfile or AndroidManifest.xml (depth 4)       -> mobile-dev
#
# Canonical stack name -> agent filename map:
#   ts-dev      -> typescript-dev.md
#   java-dev    -> java-dev.md
#   python-dev  -> python-dev.md
#   go-dev      -> go-dev.md
#   flutter-dev -> flutter-dev.md
#   mobile-dev  -> mobile-dev.md
#   angular-dev -> angular-dev.md
#   bash-dev    -> bash-dev.md      (explicit-only — no auto-detect tier)
#   embedded-dev -> embedded-dev.md (auto-detect from ESP-IDF/PlatformIO/FreeRTOS markers)
#
# Output (stdout) — KEY='VALUE' shell-evalable lines:
#   stack='<canonical-stack>'
#   agent_file='<absolute path to agent .md>'
#   sidecar_file='<absolute path to memory sidecar, if present>'
#
# Invocation:
#   load-stack-persona.sh [--stack <name>] [--project-root <dir>]
#                         [--agents-dir <dir>] [--memory-dir <dir>]
#   load-stack-persona.sh --help
#
# Exit codes:
#   0  — success (one persona resolved and loaded)
#   1  — caller error (missing/unknown flag)
#   2  — missing resource: unsupported stack OR persona file not found
#
# With several different declared stacks and no file marker, exit 2 comes with
# a note on stderr that has the word
#   reason=several-stacks-no-marker
# before the usual "unsupported stack" message. The phase-parallel scheduler
# reads that word (not the text around it) to tell this case from every other
# exit 2, so keep it stable and never print it in another case.
#

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="load-stack-persona.sh"

die() {
  local rc="$1"; shift
  printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2
  exit "$rc"
}

usage() {
  cat <<EOF
$SCRIPT_NAME — load reviewer persona + sidecar for the project stack

Usage:
  $SCRIPT_NAME [--stack <name>] [--project-root <dir>]
               [--agents-dir <dir>] [--memory-dir <dir>]
  $SCRIPT_NAME --help

Options:
  --stack <name>          Skip heuristics; force stack (one of: ts-dev, java-dev,
                          python-dev, go-dev, flutter-dev, mobile-dev, angular-dev,
                          bash-dev, embedded-dev)
  --project-root <dir>    Where to run file-glob heuristics (default: cwd)
  --agents-dir <dir>      Where to find <stack>.md agent files (default: plugin agents)
  --memory-dir <dir>      Where to find <stack>-sidecar.md (default: .gaia/memory/)
  --help                  Show this help and exit 0

Output (stdout, shell-evalable):
  stack='<canonical-stack>'
  agent_file='<path>'
  sidecar_file='<path or empty>'

Exits 2 with stderr 'unsupported stack' when no canonical file is detected.
EOF
}

STACK=""
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-}}"
AGENTS_DIR=""
MEMORY_DIR=""
STORY_FILE=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --stack)         [ "$#" -ge 2 ] || die 1 "--stack requires a name";        STACK="$2";         shift 2 ;;
    --project-root)  [ "$#" -ge 2 ] || die 1 "--project-root requires a dir";  PROJECT_ROOT="$2";  shift 2 ;;
    --agents-dir)    [ "$#" -ge 2 ] || die 1 "--agents-dir requires a dir";    AGENTS_DIR="$2";    shift 2 ;;
    --memory-dir)    [ "$#" -ge 2 ] || die 1 "--memory-dir requires a dir";    MEMORY_DIR="$2";    shift 2 ;;
    # --story-file <path>: canonical invocation form so the persona resolution
    # can key off the story's frontmatter (e.g. `stack:` field) before falling
    # back to project-root-based detection.
    --story-file)    [ "$#" -ge 2 ] || die 1 "--story-file requires a path";   STORY_FILE="$2";    shift 2 ;;
    -h|--help)       usage; exit 0 ;;
    *)               die 1 "unknown argument: $1" ;;
  esac
done

# If --story-file was passed and --stack was NOT, try to derive the stack from
# the story's `stack:` frontmatter field. Falls through to project-root-based
# file-marker detection (the legacy path) when the story lacks a stack field or
# the file is unreadable — preserves backward-compat for callers that pass only
# --project-root.
if [ -n "$STORY_FILE" ] && [ -z "$STACK" ] && [ -r "$STORY_FILE" ]; then
  _story_stack="$(awk '
    /^---[[:space:]]*$/ { n++; if (n == 2) exit }
    n == 1 && /^stack:[[:space:]]*/ {
      val = $0
      sub(/^stack:[[:space:]]*/, "", val)
      gsub(/^["\x27]|["\x27]$/, "", val)
      sub(/[[:space:]]+$/, "", val)
      if (length(val) > 0) { print val; exit }
    }
  ' "$STORY_FILE" 2>/dev/null || true)"
  if [ -n "$_story_stack" ]; then
    STACK="$_story_stack"
  fi
  # When --project-root wasn't set explicitly, default to the story file's
  # nearest project root: walk up from its dir until we find an artifact-bearing
  # marker (a .gaia/ tree). Keeps the persona/memory dirs anchored consistently.
  if [ -z "$PROJECT_ROOT" ]; then
    _story_dir="$(cd "$(dirname "$STORY_FILE")" 2>/dev/null && pwd || true)"
    _walk="$_story_dir"
    while [ -n "$_walk" ] && [ "$_walk" != "/" ]; do
      if [ -d "$_walk/.gaia" ]; then
        PROJECT_ROOT="$_walk"
        break
      fi
      _parent="$(dirname "$_walk" 2>/dev/null || printf '/')"
      [ "$_parent" = "$_walk" ] && break
      _walk="$_parent"
    done
  fi
fi

PROJECT_ROOT="${PROJECT_ROOT:-$PWD}"

# Default agents dir = sibling agents/ relative to this script's plugin tree.
if [ -z "$AGENTS_DIR" ]; then
  SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
  AGENTS_DIR="$SCRIPT_DIR/../agents"
fi
AGENTS_DIR="$(cd "$AGENTS_DIR" 2>/dev/null && pwd || true)"
[ -n "$AGENTS_DIR" ] || die 2 "agents-dir not found: ${AGENTS_DIR:-<unset>}"

# --- 1. Resolve stack ---

# canonical stack -> agent filename
canonical_to_filename() {
  case "$1" in
    ts-dev)      echo "typescript-dev.md" ;;
    java-dev)    echo "java-dev.md" ;;
    python-dev)  echo "python-dev.md" ;;
    go-dev)      echo "go-dev.md" ;;
    flutter-dev) echo "flutter-dev.md" ;;
    mobile-dev)  echo "mobile-dev.md" ;;
    angular-dev) echo "angular-dev.md" ;;
    bash-dev)      echo "bash-dev.md" ;;
    embedded-dev)  echo "embedded-dev.md" ;;
    *)             return 1 ;;
  esac
}

detect_stack_from_files() {
  local root="$1"
  # Highest-specificity wins. Order matters: angular.json beats tsconfig.json.
  # NOTE: no bash auto-detect — explicit-only via --stack/config/frontmatter.
  # *.sh files appear in nearly every repo (polyglot or not), so file-glob
  # detection would misclassify most projects. Bash resolves only through
  # explicit stack selection.
  if [ -f "$root/angular.json" ]; then
    echo "angular-dev"; return 0
  fi
  if [ -f "$root/pubspec.yaml" ]; then
    echo "flutter-dev"; return 0
  fi
  # Embedded firmware: ESP-IDF / PlatformIO / FreeRTOS markers.
  # High-specificity — sdkconfig, idf_component.yml, and platformio.ini are
  # unique to embedded projects. CMakeLists.txt is content-gated on FreeRTOS
  # to avoid false-positive detection of generic C/C++ host projects.
  if [ -f "$root/sdkconfig" ] || [ -f "$root/idf_component.yml" ] || [ -f "$root/platformio.ini" ]; then
    echo "embedded-dev"; return 0
  fi
  if [ -f "$root/CMakeLists.txt" ] && grep -qiE 'FreeRTOS|freertos' "$root/CMakeLists.txt" 2>/dev/null; then
    echo "embedded-dev"; return 0
  fi
  if [ -f "$root/go.mod" ]; then
    echo "go-dev"; return 0
  fi
  if [ -f "$root/pom.xml" ] || [ -f "$root/build.gradle" ] || [ -f "$root/build.gradle.kts" ]; then
    echo "java-dev"; return 0
  fi
  if [ -f "$root/requirements.txt" ] || [ -f "$root/pyproject.toml" ] || [ -f "$root/Pipfile" ]; then
    echo "python-dev"; return 0
  fi
  # Mobile native (AndroidManifest.xml in app/src/main or Podfile in iOS root)
  # checked BEFORE TS so an Android/iOS project that also has a tsconfig.json
  # for tooling does not get classified ts-dev.
  if [ -f "$root/Podfile" ] || find "$root" -maxdepth 4 -name AndroidManifest.xml -print -quit 2>/dev/null | grep -q .; then
    # But only when there is no top-level pubspec.yaml (Flutter wins above).
    echo "mobile-dev"; return 0
  fi
  if [ -f "$root/tsconfig.json" ] || [ -f "$root/package.json" ]; then
    echo "ts-dev"; return 0
  fi
  return 1
}

if [ -z "$STACK" ]; then
  # try resolve-config.sh project.stack
  if command -v resolve-config.sh >/dev/null 2>&1; then
    resolved="$(resolve-config.sh --field project.stack 2>/dev/null || true)"
    if [ -n "$resolved" ] && [ "$resolved" != "null" ]; then
      STACK="$resolved"
    fi
  fi
fi

# Map a declared language (or stack token) to a canonical stack. Canonical
# tokens pass through unchanged; unknown values print nothing and return 1.
language_to_canonical() {
  local v
  v="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$v" in
    ts-dev|java-dev|python-dev|go-dev|flutter-dev|mobile-dev|angular-dev|bash-dev|embedded-dev)
      echo "$v" ;;
    typescript|ts|javascript|js|node|nodejs|react|nextjs|next.js|express) echo "ts-dev" ;;
    angular)                         echo "angular-dev" ;;
    java|java-maven|java-gradle|kotlin|spring|spring-boot) echo "java-dev" ;;
    python|py|django|fastapi)        echo "python-dev" ;;
    go|golang)                       echo "go-dev" ;;
    dart|flutter)                    echo "flutter-dev" ;;
    swift|objective-c|objc|react-native|mobile) echo "mobile-dev" ;;
    bash|shell|sh|zsh)               echo "bash-dev" ;;
    c|cpp|embedded|esp-idf|freertos|firmware) echo "embedded-dev" ;;
    *) return 1 ;;
  esac
}

# Locate the team-shared project config for PROJECT_ROOT.
find_project_config() {
  local root="$1"
  if [ -n "${GAIA_SHARED_CONFIG:-}" ] && [ -f "$GAIA_SHARED_CONFIG" ]; then
    printf '%s\n' "$GAIA_SHARED_CONFIG"; return 0
  fi
  if [ -f "$root/.gaia/config/project-config.yaml" ]; then
    printf '%s\n' "$root/.gaia/config/project-config.yaml"; return 0
  fi
  return 1
}

# Print one line per declared stacks[] entry, in declaration order: its
# language, or `-` when the entry has none. Uses yq when present, otherwise a
# small awk reader for the block-style `stacks:` list that project setup
# writes. Only a `language:` key of the entry itself counts, not a nested one.
declared_stack_languages() {
  local cfg="$1"
  if command -v yq >/dev/null 2>&1; then
    yq eval '.stacks[]? | (.language // "-")' "$cfg" 2>/dev/null \
      | awk '{ print (NF ? $0 : "-") }' && return 0
  fi
  awk '
    function flush() { if (in_item) print (lang == "" ? "-" : lang); in_item = 0; lang = "" }
    /^stacks:[[:space:]]*(#.*)?$/ { in_s = 1; item_indent = -1; next }
    in_s && (/^[^[:space:]#-]/ || /^---/) { flush(); in_s = 0 }
    !in_s || /^[[:space:]]*(#.*)?$/ { next }
    {
      line = $0
      match(line, /^ */); indent = RLENGTH
      if (line ~ /^ *-([[:space:]]|$)/ && (item_indent < 0 || indent == item_indent)) {
        flush(); in_item = 1; item_indent = indent; key_indent = -1
        # Blank the dash, so that the first key of the entry is read like the rest.
        sub(/-/, " ", line)
        if (line ~ /^[[:space:]]*$/) next
        match(line, /^ */); indent = RLENGTH
      }
      if (!in_item) next
      if (key_indent < 0) key_indent = indent
      if (indent != key_indent || line !~ /^ *language:([[:space:]]|$)/) next
      val = line
      sub(/^ *language:[[:space:]]*/, "", val)
      sub(/[[:space:]]+#.*$/, "", val)
      sub(/[[:space:]]+$/, "", val)
      gsub(/^["\047]|["\047]$/, "", val)
      lang = val
    }
    END { flush() }
  ' "$cfg" 2>/dev/null
}

# Print why the config cannot be used, or nothing when it looks usable. A yq
# that cannot even read a one-line probe is treated as absent, so an unsuitable
# yq never makes a good config look bad.
config_problem() {
  local cfg="$1" rest
  if [ ! -r "$cfg" ]; then
    echo "cannot be read"
  elif [ "$(printf 'a: 1\n' | yq eval '.a' - 2>/dev/null || true)" = "1" ]; then
    yq eval '.' "$cfg" >/dev/null 2>&1 || echo "is not valid YAML"
  else
    rest="$(sed -n 's/^stacks:[[:space:]]\{1,\}//p' "$cfg" 2>/dev/null | sed -n '1s/[[:space:]]*$//p')"
    case "$rest" in
      ''|'#'*|'[]'|'[] #'*|'~'|'~ #'*|null|'null #'*) ;;
      *) echo "has a stacks list that cannot be read without yq" ;;
    esac
  fi
}

# Resolve the stack declared in project-config.yaml (stacks[].language).
# Prints a persona only when every declared stack maps to that same one
# (ts-dev becomes angular-dev when the file markers say so). Otherwise prints
# nothing and returns:
#   1 - nothing usable is declared: no config or no stacks, a config that
#       cannot be read or parsed, or no declared stack has a language with a
#       persona (in the last two cases one note on stderr says why)
#   3 - several different stacks: two or more personas, or a supported
#       language next to an entry with an unsupported or missing one
resolve_declared_stack() {
  local root="$1" cfg lang canon persona="" differ=0 reason unusable="" problem
  cfg="$(find_project_config "$root")" || return 1
  problem="$(config_problem "$cfg")"
  if [ -n "$problem" ]; then
    printf '%s: note: the project config %s, so only the file markers decide: %s\n' \
      "${SCRIPT_NAME:-load-stack-persona.sh}" "$problem" "$cfg" >&2
    return 1
  fi
  while IFS= read -r lang; do
    [ -n "$lang" ] || continue
    if ! canon="$(language_to_canonical "$lang")"; then
      differ=1
      if [ "$lang" = "-" ]; then reason="an entry without a language"; else reason="'$lang'"; fi
      case ", $unusable, " in
        *", $reason, "*) ;;
        *) unusable="${unusable:+$unusable, }$reason" ;;
      esac
    elif [ -z "$persona" ]; then
      persona="$canon"
    elif [ "$canon" != "$persona" ]; then
      differ=1
    fi
  done <<< "$(declared_stack_languages "$cfg")"
  if [ -z "$persona" ]; then
    [ -z "$unusable" ] || printf '%s: note: no declared stack has a language with a developer persona (%s), so only the file markers decide\n' \
      "${SCRIPT_NAME:-load-stack-persona.sh}" "$unusable" >&2
    return 1
  fi
  [ "$differ" -eq 0 ] || return 3
  if [ "$persona" = "ts-dev" ] \
    && [ "$(detect_stack_from_files "$root" 2>/dev/null || true)" = "angular-dev" ]; then
    persona="angular-dev"
  fi
  echo "$persona"
}

# Normalise a story-frontmatter value such as `typescript` or `bash` to its
# canonical token; unknown values are left as-is so they fail loudly below.
if [ -n "$STACK" ]; then
  if _canon="$(language_to_canonical "$STACK")"; then
    STACK="$_canon"
  fi
fi

DECLARED_RC=0
if [ -z "$STACK" ]; then
  # The stack declared in project-config.yaml wins over file markers, unless
  # several different stacks are declared (status 3): then the markers decide.
  STACK="$(resolve_declared_stack "$PROJECT_ROOT")" || DECLARED_RC=$?
fi

if [ -z "$STACK" ]; then
  if ! STACK="$(detect_stack_from_files "$PROJECT_ROOT")"; then
    if [ "$DECLARED_RC" -eq 3 ]; then
      printf '%s: note: reason=several-stacks-no-marker — several different stacks are declared in the project config and no file marker decides between them; set stack: in the story, or pass --stack\n' \
        "$SCRIPT_NAME" >&2
    fi
    printf '%s: unsupported stack: no canonical stack file detected under %s\n' "$SCRIPT_NAME" "$PROJECT_ROOT" >&2
    exit 2
  fi
  if [ "$DECLARED_RC" -eq 3 ]; then
    printf '%s: note: several different stacks are declared in the project config, so the file markers decide: %s\n' \
      "$SCRIPT_NAME" "$STACK" >&2
  fi
fi

# Validate the canonical stack name and resolve filename.
if ! AGENT_FILENAME="$(canonical_to_filename "$STACK")"; then
  printf '%s: unsupported stack: %s (expected one of: ts-dev, java-dev, python-dev, go-dev, flutter-dev, mobile-dev, angular-dev, bash-dev, embedded-dev)\n' \
    "$SCRIPT_NAME" "$STACK" >&2
  exit 2
fi

AGENT_FILE="$AGENTS_DIR/$AGENT_FILENAME"
if [ ! -r "$AGENT_FILE" ]; then
  printf '%s: persona file not found: %s\n' "$SCRIPT_NAME" "$AGENT_FILE" >&2
  exit 2
fi

# --- 2. Memory sidecar (lazy, optional) ---
SIDECAR_FILE=""
if [ -n "${MEMORY_DIR:-}" ] && [ -d "$MEMORY_DIR" ]; then
  CAND="$MEMORY_DIR/${STACK}-sidecar.md"
  if [ -r "$CAND" ]; then
    SIDECAR_FILE="$CAND"
  fi
fi

# --- 3. Emit shell-evalable payload ---
printf "stack='%s'\n" "$STACK"
printf "agent_file='%s'\n" "$AGENT_FILE"
printf "sidecar_file='%s'\n" "$SIDECAR_FILE"
exit 0
