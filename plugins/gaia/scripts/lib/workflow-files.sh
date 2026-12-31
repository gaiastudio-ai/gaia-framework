#!/usr/bin/env bash
# workflow-files.sh — the one way to list the files of .github/workflows.
# Sourceable, NOT executable.  Works on bash 3.2.
#
# Exposes:
#   gaia_workflow_files <folder>
#     Prints <kind> NUL <path> NUL for every entry of the folder that ends in
#     .yml or .yaml, in any case, sorted by name.  Names that start with a dot
#     and names with spaces or line breaks are listed like any other; GitHub
#     runs a workflow whose name starts with a dot.  Read it with:
#       while IFS= read -r -d '' kind && IFS= read -r -d '' path; do ...
#       done < <(gaia_workflow_files "$folder")
#   gaia_workflow_kind_text <kind>
#     Prints why an entry of this kind is not read; nothing for "file".
#
# Kinds:
#   file        a regular file that can be read, .yml or .yaml in lower case
#   capitals    an extension such as .YML; whether GitHub runs it is not known
#   link        a symbolic link, or a file in a folder that is one, or whose
#               parent (.github) is one; whether GitHub follows it is not known
#   unreadable  a regular file without read permission
#   special     anything else that is not a regular file, such as a pipe
#   folder      a folder; GitHub does not look for workflows in it

if [ "${_GAIA_WORKFLOW_FILES_LOADED:-0}" = "1" ]; then
  return 0 2>/dev/null || true
fi
_GAIA_WORKFLOW_FILES_LOADED=1

# In a subshell: neither the shell options nor GLOBIGNORE of the caller may
# hide a file, and nothing set here reaches the caller.
gaia_workflow_files() (
  unset GLOBIGNORE
  set +f
  shopt -s dotglob nullglob
  shopt -u failglob nocasematch nocaseglob
  LC_ALL=C
  folder="${1%/}"
  linked=0
  if [ -L "$folder" ] || [ -L "${folder%/*}" ]; then linked=1; fi
  for path in "$folder"/*; do
    case "$path" in
      *.[yY][mM][lL]|*.[yY][aA][mM][lL]) ;;
      *) continue ;;
    esac
    if [ -L "$path" ]; then kind="link"
    elif [ -d "$path" ]; then kind="folder"
    elif [ "$linked" -eq 1 ]; then kind="link"
    elif [ ! -f "$path" ]; then kind="special"
    else
      case "$path" in
        *.yml|*.yaml) if [ -r "$path" ]; then kind="file"; else kind="unreadable"; fi ;;
        *) kind="capitals" ;;
      esac
    fi
    printf '%s\0%s\0' "$kind" "$path"
  done
)

gaia_workflow_kind_text() {
  case "$1" in
    file)       ;;
    capitals)   printf 'extension not in lower case' ;;
    link)       printf 'a link' ;;
    unreadable) printf 'no permission to read it' ;;
    folder)     printf 'a folder' ;;
    *)          printf 'not a regular file' ;;
  esac
}
