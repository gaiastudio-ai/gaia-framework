#!/usr/bin/env bash
# auto-rename-migration.sh — One-shot per-file auto-rename migration for the
# CI customization layered model. Sourceable, NOT executable.
#
# Exposes:
#   gaia_auto_rename_migration [--force]
#     Scans the .yml files in ${PROJECT_ROOT}/.github/workflows, also those
#     whose name starts with a dot. Names every other unprefixed workflow file
#     that it does not rename (such as .yaml files and links) on stderr. For
#     each file whose prefix-detection classification is `unprefixed`, prompts
#     the user with three branches:
#       (y) rename to gaia-{base}.yml + scaffold overlay stubs
#       (n) rename to user-{base}.yml (no overlays, byte-identical content)
#       (s) skip-all — write ${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/memory/.config-stale
#
# Non-interactive (GAIA_NONINTERACTIVE=1) flow:
#   BOTH --force CLI arg AND GAIA_MIGRATE_ALLOW_FORCE=1 env-var required;
#   otherwise HALT with the canonical message.
#
# Nothing is written over:
#   A new name is taken when the folder has any entry with it (file, folder,
#   link), also when only capital and small letters differ, or when another file
#   of the same run gets it. For gaia-{base}.yml the names of the two overlay
#   files count as well. All names are checked before the first rename and once
#   more at the rename itself. A file whose new name is taken stays as it is.
#   A file that is saved while it is renamed keeps its name and the new content.
#
# Backup contract:
#   .gaia-backup/ci-regen-{ISO-8601-timestamp}/ at PROJECT_ROOT (not under
#   .gaia/), mode 0755, files mode 0644, sha256-verified byte-identical copy
#   of every file the migration is about to mutate. Every run has a folder of
#   its own (a second one in the same second ends in -2). A file whose backup
#   cannot be written or checked is not renamed.
#
# Per-file decision override (for non-interactive bats coverage):
#   GAIA_MIGRATE_DECISION_{basename_with_underscores}=y|n|s
#   e.g., GAIA_MIGRATE_DECISION_ci_yml=y to set the y-branch for ci.yml.
#   GAIA_MIGRATE_NEW_NAME_{basename_with_underscores}=<file name>
#   another new name for this file, with decision y (gaia-*.yml) or n
#   (user-*.yml), for when the usual one is taken.
#
# Exit codes of gaia_auto_rename_migration:
#   0  every file was handled as decided
#   1  halted, or a file could not be backed up, renamed or marked
#   3  a new name is taken or cannot be used; the other files were handled
#
# Source guard: _GAIA_AUTO_RENAME_MIGRATION_LOADED=1 after first source.

if [ "${_GAIA_AUTO_RENAME_MIGRATION_LOADED:-0}" = "1" ]; then
  return 0 2>/dev/null || true
fi
_GAIA_AUTO_RENAME_MIGRATION_LOADED=1

LC_ALL=C
export LC_ALL

# Canonical state-tree root.
PROJECT_ROOT="${PROJECT_ROOT:-${CLAUDE_PROJECT_ROOT:-${PROJECT_PATH:-}}}"

# Internal: source the prefix-detection helper.
_gaia_arm_dir="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck disable=SC1091
. "$_gaia_arm_dir/ci-prefix-detection.sh"
# shellcheck disable=SC1091
. "$_gaia_arm_dir/workflow-files.sh"
# shellcheck disable=SC1091
. "$_gaia_arm_dir/keep-user-files.sh"

# Internal: write a fresh ISO-8601 UTC timestamp to stdout (filesystem-safe).
_gaia_arm_timestamp() {
  date -u +'%Y%m%dT%H%M%SZ'
}

# Internal: convert a basename to the env-var-safe form used for the
# GAIA_MIGRATE_DECISION_* override (e.g., ci.yml → ci_yml). Every character
# that a variable name cannot hold becomes an underscore.
_gaia_arm_decision_env_key() {
  local base="$1"
  printf 'GAIA_MIGRATE_DECISION_%s' "$(printf '%s' "$base" | tr -c 'A-Za-z0-9_' '_')"
}

# Internal: the value of GAIA_MIGRATE_NEW_NAME_* for a file, or nothing.
_gaia_arm_get_new_name() {
  local env_key
  env_key=$(_gaia_arm_decision_env_key "$1")
  env_key="GAIA_MIGRATE_NEW_NAME_${env_key#GAIA_MIGRATE_DECISION_}"
  printf '%s' "${!env_key:-}"
}

_gaia_arm_say() {
  printf 'auto-rename-migration.sh: %s\n' "$1" >&2
}

# Internal: write the `.gaia/memory/.config-stale` stale-flag marker.
_gaia_arm_write_stale_flag() {
  local memory_dir="$1"
  local reason="${2:-deferred-migration}"
  mkdir -p "$memory_dir" || return 1
  # A link would lead the text into another file.
  if [ -L "$memory_dir/.config-stale" ]; then return 1; fi
  if [ -e "$memory_dir/.config-stale" ] && [ ! -f "$memory_dir/.config-stale" ]; then return 1; fi
  local ts
  ts="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
  cat >| "$memory_dir/.config-stale" <<EOF
# .config-stale — stale-flag registry
timestamp: $ts
originating_skill: auto-rename-migration.sh
reason: $reason
EOF
}

# Internal: write stdin to a NEW file. An entry that exists, a link without a
# target included, is never touched. On a failure nothing is left behind.
_gaia_arm_new_file() (
  set -C
  { exec 3> "$1"; } 2>/dev/null || exit 1
  if cat >&3 && exec 3>&-; then exit 0; fi
  rm -f -- "$1"
  exit 1
)

# Internal: scaffold the two overlay stubs for a gaia-{base}.yml file. When one
# cannot be made, neither stays and the result is 1.
_gaia_arm_scaffold_overlays() {
  local workflows_dir="$1"
  local base="$2"      # base name WITHOUT the gaia- prefix and WITHOUT .yml extension

  local jobs_overlay="$workflows_dir/gaia-${base}.user-jobs.yml"
  local steps_overlay="$workflows_dir/gaia-${base}.user-steps.yml"

  _gaia_arm_new_file "$jobs_overlay" <<'YAML' || return 1
# User-jobs overlay — merged into the managed jobs: map at /gaia-config-ci
# --regenerate time. Add custom jobs here. The stitcher rejects job names
# colliding with GAIA-template jobs.
#
# Example:
#   jobs:
#     coverage-upload:
#       runs-on: ubuntu-latest
#       steps:
#         - run: echo coverage
jobs: {}
YAML

  if ! _gaia_arm_new_file "$steps_overlay" <<'YAML'
# User-steps overlay — block-level splicing around the managed steps block.
# steps_before_gaia goes BEFORE the managed steps; steps_after_gaia goes AFTER.
steps_before_gaia: []
steps_after_gaia: []
YAML
  then
    rm -f -- "$jobs_overlay"
    return 1
  fi

  chmod 0644 "$jobs_overlay" "$steps_overlay" 2>/dev/null || true
}

# Internal: the entry of <folder> that has the name <name>, as it is written on
# the disk; nothing when the name is free. Capital and small letters count as
# the same on every file system: a repository with both names cannot be checked
# out on a computer that ignores them. The file system is asked as well, for
# two forms of one letter. <reserved> holds one line <new name>/<old name> for
# each file that gets its name in this run; such a hit is printed as that line.
_gaia_arm_in_the_way() (
  folder="$1"; reserved="$2"; name="$3"
  unset GLOBIGNORE
  set +f
  # Letters outside ASCII are compared only in a UTF-8 locale.
  letter=$'\303\244'
  { LC_ALL=C.UTF-8
    if [ "${#letter}" -ne 1 ]; then LC_ALL=en_US.UTF-8; fi
    if [ "${#letter}" -ne 1 ]; then LC_ALL=C; fi
  } 2>/dev/null
  shopt -s nocasematch
  for path in "$folder"/*; do
    if [[ "${path##*/}" == "$name" ]]; then printf '%s' "${path##*/}"; exit 0; fi
  done
  if [ -e "$folder/$name" ] || [ -L "$folder/$name" ]; then
    # Another form of the name: the entry with the same number is meant.
    IFS=' ' read -r inode path < <(ls -di "$folder/$name" 2>/dev/null)
    for path in "$folder"/*; do
      IFS=' ' read -r other hit < <(ls -di "$path" 2>/dev/null)
      if [ "$other" = "$inode" ]; then printf '%s' "${path##*/}"; exit 0; fi
    done
    printf '%s' "$name"
    exit 0
  fi
  set -f
  IFS=$'\n'
  for path in $reserved; do
    if [[ "${path%%/*}" == "$name" ]]; then printf '%s' "$path"; exit 0; fi
  done
  exit 0
)

# Internal: the names that a rename to <new name> needs, one per line.
_gaia_arm_names() {
  printf '%s\n' "$1"
  case "$1" in
    gaia-*) printf '%s\n' "${1%.yml}.user-jobs.yml" "${1%.yml}.user-steps.yml" ;;
  esac
}

# Internal: the first thing in the way of a rename to <new name>, or nothing.
_gaia_arm_blocker() {
  local folder="$1" reserved="$2" new="$3" name hit
  while IFS= read -r name; do
    hit="$(_gaia_arm_in_the_way "$folder" "$reserved" "$name")"
    if [ -n "$hit" ]; then printf '%s' "$hit"; return 0; fi
  done < <(_gaia_arm_names "$new")
}

# Internal: the lines <new name>/<old name> for a file that gets <new name>.
_gaia_arm_reserve() {
  local name
  while IFS= read -r name; do
    printf '%s/%s\n' "$name" "$2"
  done < <(_gaia_arm_names "$1")
}

# Internal: say what can be done for a file that cannot get its new name. Adds
# the name it offers to $offered of the caller, so that no name is offered twice.
_gaia_arm_say_choices() {
  local folder="$1" reserved="$2" old="$3" prefix="$4"
  local key letter=n n=2 free
  key="$(_gaia_arm_decision_env_key "$old")"
  if [ "$prefix" = "gaia-" ]; then letter=y; fi
  free="${prefix}${old%.yml}-$n.yml"
  while [ -n "$(_gaia_arm_blocker "$folder" "$reserved$offered" "$free")" ]; do
    n=$((n + 1))
    free="${prefix}${old%.yml}-$n.yml"
  done
  offered="$offered$(_gaia_arm_reserve "$free" "$old")"$'\n'
  # The line is made to be copied into a shell.
  free="$(printf '%q' "$free")"
  _gaia_arm_say "  choose: another new name that is free ($key=$letter and GAIA_MIGRATE_NEW_NAME_${key#GAIA_MIGRATE_DECISION_}=$free), or leave $old as it is ($key=s)"
}

# Internal: say that a new name is taken, with both files and the choices.
_gaia_arm_say_taken() {
  local folder="$1" reserved="$2" old="$3" new="$4" hit="$5" what
  case "$hit" in
    */*) what="${hit%%/*} is the new name of ${hit#*/} in this run" ;;
    *)   what="$hit exists"
         if [ -L "$folder/$hit" ]; then what="$what (a link)"
         elif [ -d "$folder/$hit" ]; then what="$what (a folder)"; fi ;;
  esac
  _gaia_arm_say "NAME TAKEN: $old cannot become $new: $what. Nothing is written over"
  _gaia_arm_say_choices "$folder" "$reserved" "$old" "${new%%-*}-"
}

# Internal: why <new name> cannot be used with <prefix>; nothing when it can.
_gaia_arm_name_problem() {
  local prefix="$1" new="$2"
  case "$new" in
    *[[:cntrl:]]*)  printf 'it holds a control character' ;;
    */*)            printf 'it holds a slash' ;;
    "$prefix.yml")  printf 'it has nothing between %s and .yml' "$prefix" ;;
    "$prefix"*.yml) ;;
    "$prefix"*)     printf 'it does not end in .yml' ;;
    *)              printf 'it does not begin with %s' "$prefix" ;;
  esac
}

# Internal: give <file> the name <target> without ever writing over an entry.
# <copy> is the checked backup. The file first gets a private name; only then is
# it certain that nobody saves a new version over it, and it is compared with
# the backup once more.
#   0  renamed
#   1  not renamed, the file has its old name
#   4  not renamed, the file was saved in the meantime; the new version stays
#   5  renamed, and a new file with the old name was saved in the meantime
#   6  the version in between is only left under the private name
# Prints the private name when something is left under it.
_gaia_arm_move() (
  file="$1"; target="$2"; copy="$3"
  if [ -e "$target" ] || [ -L "$target" ]; then exit 1; fi
  aside="$(mktemp -d "$file.gaia-rename.XXXXXX" 2>/dev/null)" || exit 1
  held="$aside/${file##*/}"
  # A few milliseconds that are not to be interrupted halfway.
  trap '' HUP INT TERM
  if ! mv -- "$file" "$held" 2>/dev/null; then
    rmdir "$aside" 2>/dev/null || true
    exit 1
  fi
  rc=0
  if [ -L "$held" ] || [ ! -f "$held" ] || ! cmp -s "$held" "$copy"; then
    rc=4
    if ! _gaia_keep_put_back "$held" "$file"; then printf '%s' "$held"; exit 6; fi
  elif [ -e "$file" ] || [ -L "$file" ]; then
    rc=4
  elif ! _gaia_keep_put "$held" "$target"; then
    rc=1
    # When the old name is taken again, a new version was saved.
    _gaia_keep_put_back "$held" "$file" || rc=4
  fi
  # What is left under the private name now is the version in the backup.
  rm -f -- "${held:?}" 2>/dev/null || true
  rmdir "$aside" 2>/dev/null || true
  if [ -e "$held" ]; then printf '%s' "$held"; fi
  if [ "$rc" -eq 0 ] && { [ -e "$file" ] || [ -L "$file" ]; }; then rc=5; fi
  exit "$rc"
)

# Internal: the sha256 of a file, or nothing.
_gaia_arm_sha256() {
  local sum
  sum="$(shasum -a 256 < "$1" 2>/dev/null)" || return 0
  sum="${sum%% *}"
  if [ "${#sum}" -eq 64 ]; then printf '%s' "$sum"; fi
}

# Internal: make a new backup folder for this run and print its path.
_gaia_arm_backup_dir() {
  local parent="$1/.gaia-backup" stem dir n=1
  if [ ! -d "$parent" ]; then
    install -d -m 0755 "$parent" 2>/dev/null || mkdir -p "$parent" 2>/dev/null || return 1
  fi
  stem="$parent/ci-regen-$(_gaia_arm_timestamp)"
  dir="$stem"
  # mkdir without -p fails when the name exists, so no two runs share a folder.
  until mkdir -m 0755 "$dir" 2>/dev/null; do
    if [ ! -e "$dir" ] && [ ! -L "$dir" ]; then return 1; fi
    n=$((n + 1))
    dir="$stem-$n"
  done
  printf '%s' "$dir"
}

# Internal: copy a file into the backup folder of this run, checked with its
# sha256. Prints why when that fails; then the folder is as it was before.
_gaia_arm_backup_one() {
  local file="$1"
  local backup_root="$2"
  local base="${1##*/}"
  local copy="$backup_root/$base" manifest="$backup_root/.sha256-manifest"
  local src_sha bak_sha

  src_sha="$(_gaia_arm_sha256 "$file")"
  if [ -z "$src_sha" ]; then
    printf 'its backup cannot be checked: shasum is missing or failed'
    return 1
  fi
  if ! _gaia_arm_new_file "$copy" < "$file"; then
    printf 'its backup cannot be written to %s' "$backup_root"
    return 1
  fi
  chmod 0644 "$copy" 2>/dev/null || true
  bak_sha="$(_gaia_arm_sha256 "$copy")"
  if [ "$src_sha" != "$bak_sha" ]; then
    rm -f -- "$copy"
    printf 'backup sha256 mismatch'
    return 1
  fi

  # Manifest: one line `<sha256>  <relpath>` for every backed-up file, replaced
  # as a whole. verify-backup-integrity.sh reads this file as its expected-state
  # source of truth.
  if ! ( if [ -f "$manifest" ]; then cat "$manifest" || exit 1; fi
         printf '%s  %s\n' "$bak_sha" "$base" ) 2>/dev/null >| "$manifest.new" \
     || ! mv -f "$manifest.new" "$manifest" 2>/dev/null; then
    rm -f -- "$manifest.new" "$copy"
    printf 'the list of the backup cannot be written to %s' "$backup_root"
    return 1
  fi
}

# Internal: read per-file decision. Order:
#   1. GAIA_MIGRATE_DECISION_{base} env-var (bats / non-interactive)
#   2. AskUserQuestion (interactive — orchestrated by the SKILL.md caller,
#      NOT this script; this script only consumes the decision env-var the
#      orchestrator sets after the prompt resolves)
#   3. Default to 's' (skip-all) when no decision is available — SAFE default
_gaia_arm_get_decision() {
  local base="$1"
  local env_key
  env_key=$(_gaia_arm_decision_env_key "$base")
  local v="${!env_key:-}"
  if [ -n "$v" ]; then
    printf '%s' "$v"
    return 0
  fi
  printf 's'
}

gaia_auto_rename_migration() {
  local force=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --force) force=1; shift ;;
      *) shift ;;
    esac
  done

  local project_root="${PROJECT_ROOT:-$(pwd)}"
  local workflows_dir="$project_root/.github/workflows"
  # The .config-stale marker lives under the canonical .gaia/memory tree
  # (legacy _memory removed with the consolidation migration).
  local memory_dir="${PROJECT_ROOT:+${PROJECT_ROOT%/}/}.gaia/memory"

  if [ ! -d "$workflows_dir" ]; then
    return 0
  fi

  if [ ! -r "$workflows_dir" ] || [ ! -x "$workflows_dir" ]; then
    printf 'auto-rename-migration.sh: %s cannot be read\n' "$workflows_dir" >&2
    return 1
  fi

  # Enumerate candidate files: every .yml file that can be renamed safely. The
  # others are named, so that none is passed over in silence.
  local candidates=()
  local f kind why
  while IFS= read -r -d '' kind && IFS= read -r -d '' f; do
    [ "$(gaia_ci_classify "$f")" = "unprefixed" ] || continue
    why="$(gaia_workflow_kind_text "$kind")"
    if [ -z "$why" ]; then
      case "${f##*/}" in
        *[[:cntrl:]]*) why="line break in its name" ;;
        *.yaml)        why="extension .yaml" ;;
      esac
    fi
    if [ -z "$why" ]; then
      candidates+=("$f")
    else
      printf 'auto-rename-migration.sh: not renamed: %s (%s)\n' \
        "$(printf '%s' "${f##*/}" | tr '[:cntrl:]' ' ')" "$why" >&2
    fi
  done < <(gaia_workflow_files "$workflows_dir")

  if [ "${#candidates[@]}" -eq 0 ]; then
    # No candidates — already migrated or nothing to do.
    return 0
  fi

  # Non-interactive guard: non-interactive mode requires BOTH
  # --force AND GAIA_MIGRATE_ALLOW_FORCE=1.
  if [ "${GAIA_NONINTERACTIVE:-0}" = "1" ]; then
    if [ "$force" -ne 1 ] || [ "${GAIA_MIGRATE_ALLOW_FORCE:-0}" != "1" ]; then
      printf 'auto-rename-migration.sh: HALT: non-interactive auto-rename migration requires --force AND GAIA_MIGRATE_ALLOW_FORCE=1\n' >&2
      return 1
    fi
  fi

  # Before anything is changed: which new names are taken? First the files with
  # a decision, then the others, for which both prefixes are possible.
  local i base decision prefix new hit why stem
  local reserved="" possible="" offered="" left="" failed=0 taken=0
  local targets=()
  for i in "${!candidates[@]}"; do
    base="${candidates[$i]##*/}"
    targets[i]=""
    case "$(_gaia_arm_get_decision "$base")" in
      y|Y) prefix="gaia-" ;;
      n|N) prefix="user-" ;;
      *)   continue ;;
    esac
    new="$(_gaia_arm_get_new_name "$base")"
    if [ -n "$new" ]; then
      why="$(_gaia_arm_name_problem "$prefix" "$new")"
      if [ -n "$why" ]; then
        _gaia_arm_say "NAME REFUSED: $base cannot become $(printf '%s' "$new" | tr '[:cntrl:]' ' '): $why"
        _gaia_arm_say_choices "$workflows_dir" "$reserved" "$base" "$prefix"
        taken=1; left="$left, $base"
        continue
      fi
    else
      new="$prefix$base"
    fi
    hit="$(_gaia_arm_blocker "$workflows_dir" "$reserved" "$new")"
    if [ -n "$hit" ]; then
      _gaia_arm_say_taken "$workflows_dir" "$reserved" "$base" "$new" "$hit"
      taken=1; left="$left, $base"
      continue
    fi
    targets[i]="$new"
    reserved="$reserved$(_gaia_arm_reserve "$new" "$base")"$'\n'
  done
  possible="$reserved"
  for i in "${!candidates[@]}"; do
    base="${candidates[$i]##*/}"
    case "$(_gaia_arm_get_decision "$base")" in y|Y|n|N) continue ;; esac
    why=""
    for prefix in user- gaia-; do
      hit="$(_gaia_arm_blocker "$workflows_dir" "$possible" "$prefix$base")"
      if [ -n "$hit" ]; then
        _gaia_arm_say_taken "$workflows_dir" "$possible" "$base" "$prefix$base" "$hit"
        why="$hit"
      fi
    done
    possible="$possible$(_gaia_arm_reserve "user-$base" "$base")"$'\n'
    possible="$possible$(_gaia_arm_reserve "gaia-$base" "$base")"$'\n'
    # Who chose s has left the file on purpose.
    stem="$(_gaia_arm_decision_env_key "$base")"
    case "${!stem:-}" in
      s|S) ;;
      *) if [ -n "$why" ]; then taken=1; left="$left, $base"; fi ;;
    esac
  done

  # Process each candidate. The backup folder is made for the first rename.
  local backup_root="" moved held
  for i in "${!candidates[@]}"; do
    f="${candidates[$i]}"
    base="${f##*/}"               # e.g., ci.yml
    new="${targets[$i]}"          # e.g., user-ci.yml; empty when it stays
    decision=$(_gaia_arm_get_decision "$base")

    case "$decision" in
      y|Y|n|N)
        [ -n "$new" ] || continue
        why=""; hit=""; moved=1; held=""
        # Backup-first.
        if [ -z "$backup_root" ]; then
          backup_root="$(_gaia_arm_backup_dir "$project_root")" \
            || why="no backup folder can be made in $project_root/.gaia-backup"
        fi
        if [ -z "$why" ]; then why="$(_gaia_arm_backup_one "$f" "$backup_root")" || true; fi
        if [ -z "$why" ]; then
          # Once more: another program may have taken the name since the check.
          hit="$(_gaia_arm_blocker "$workflows_dir" "" "$new")"
          if [ -z "$hit" ]; then
            why="it could not be renamed to $new in $workflows_dir"
            case "$new" in
              gaia-*)
                # Overlay stubs first: when the rename fails, they go again.
                stem="${new#gaia-}"; stem="${stem%.yml}"
                if _gaia_arm_scaffold_overlays "$workflows_dir" "$stem"; then
                  held="$(_gaia_arm_move "$f" "$workflows_dir/$new" "$backup_root/$base")" && moved=0 || moved=$?
                  case "$moved" in
                    0|5) ;;
                    *) rm -f -- "${workflows_dir:?}/gaia-${stem:?}.user-jobs.yml" "${workflows_dir:?}/gaia-${stem:?}.user-steps.yml" ;;
                  esac
                fi ;;
              *)
                held="$(_gaia_arm_move "$f" "$workflows_dir/$new" "$backup_root/$base")" && moved=0 || moved=$? ;;
            esac
            case "$moved" in
              0|5) why="" ;;
              4) why="it was saved by another program during the rename. Nothing is lost; run this again" ;;
              6) why="it was saved twice by another program during the rename. The version in between is $held" ;;
              *) hit="$(_gaia_arm_blocker "$workflows_dir" "" "$new")" ;;
            esac
            if [ -n "$held" ] && [ "$moved" -ne 6 ]; then
              _gaia_arm_say "a second copy of $base could not be removed: $held"
            fi
          fi
        fi
        if [ -n "$hit" ]; then
          _gaia_arm_say_taken "$workflows_dir" "$reserved" "$base" "$new" "$hit"
          taken=1; left="$left, $base"
          continue
        fi
        if [ -n "$why" ]; then
          _gaia_arm_say "$base is not renamed: $why"
          failed=1; left="$left, $base"
          continue
        fi
        chmod 0644 "$workflows_dir/$new" 2>/dev/null || true
        case "$new" in
          gaia-*) _gaia_arm_say "$base → $new (Y-branch + overlay stubs scaffolded)"
                  _gaia_arm_say "  $base as it was: .gaia-backup/${backup_root##*/}/$base" ;;
          *)      _gaia_arm_say "$base → $new (N-branch, no overlays)" ;;
        esac
        if [ "$moved" -eq 5 ]; then
          _gaia_arm_say "$base was saved anew by another program during the rename: $base and $new both exist now"
          failed=1; left="$left, $base"
        fi
        ;;
      s|S)
        if _gaia_arm_write_stale_flag "$memory_dir" "skip-all on $base — deferred migration" 2>/dev/null; then
          _gaia_arm_say "WARNING: deferred migration for $base — .gaia/memory/.config-stale written"
        else
          _gaia_arm_say "WARNING: deferred migration for $base — .gaia/memory/.config-stale could not be written"
          failed=1
        fi
        ;;
      *)
        _gaia_arm_say "invalid decision $decision for $base — skipping"
        ;;
    esac
  done
  # An empty folder: not one backup could be made.
  if [ -n "$backup_root" ]; then rmdir "$backup_root" 2>/dev/null || true; fi

  if [ -n "$left" ]; then _gaia_arm_say "NOT RENAMED: ${left#, }"; fi
  if [ "$failed" -ne 0 ]; then return 1; fi
  if [ "$taken" -ne 0 ]; then return 3; fi
  return 0
}
