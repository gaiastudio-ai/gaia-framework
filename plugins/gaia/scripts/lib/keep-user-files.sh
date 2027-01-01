#!/usr/bin/env bash
# keep-user-files.sh — give a file a name without ever writing over an entry.
# Sourceable, NOT executable. Shared by the CI generator and the auto-rename.
#
#   _gaia_keep_put <from> <name>       <name> gets the content of <from>, only
#                                      when it is free. <from> stays.
#   _gaia_keep_put_back <held> <name>  <held> gets its old name back, only when
#                                      it is free; otherwise <held> stays.
#
#   _gaia_keep_slice <out> <backup script>   (the new config slice on stdin)
#                                      may <out> be written? Yes when it is free,
#                                      empty, or an earlier slice, which is
#                                      copied first when it differs.
#
# A name is free when nothing has it: no file, no folder, no link, also no link
# without a target. The first two return 1 when <name> was not given.
#
# Source guard: _GAIA_KEEP_USER_FILES_LOADED=1 after first source.

if [ "${_GAIA_KEEP_USER_FILES_LOADED:-0}" = "1" ]; then
  return 0 2>/dev/null || true
fi
_GAIA_KEEP_USER_FILES_LOADED=1

_gaia_keep_put() (
  from="$1"; name="$2"; base="${1##*/}"
  if [ -e "$name" ] || [ -L "$name" ]; then exit 1; fi
  # A hard link cannot replace anything.
  if ln "$from" "$name" 2>/dev/null; then
    # A folder that comes up in this very moment gets the link inside.
    if [ -d "$name" ]; then
      if [ "$name/$base" -ef "$from" ]; then rm -f -- "${name:?}/${base:?}"; fi
      exit 1
    fi
    if [ "$from" -ef "$name" ]; then exit 0; fi
    exit 1
  fi
  # No hard links here: a new file with the same content.
  set -C
  { exec 3> "$name"; } 2>/dev/null || exit 1
  if cat < "$from" >&3 && exec 3>&- && cmp -s "$from" "$name"; then exit 0; fi
  _gaia_keep_remove_part "$from" "$name"
  exit 1
)

# Remove the unfinished copy <name> of <from>. Another program may have saved
# its own version over it: then it is no beginning of <from>, and it stays.
_gaia_keep_remove_part() (
  from="$1"; name="$2"; part="$2"
  if aside="$(mktemp -d "$name.gaia-part.XXXXXX" 2>/dev/null)"; then
    part="$aside/${name##*/}"
    mv -- "$name" "$part" 2>/dev/null || true
  fi
  # An empty one is asked first: head of macOS refuses to read 0 bytes.
  if [ -f "$part" ] && [ ! -L "$part" ] \
     && { [ ! -s "$part" ] \
          || head -c "$(wc -c < "$part" | tr -d ' ')" "$from" 2>/dev/null | cmp -s - "$part"; }; then
    rm -f -- "${part:?}"
  elif [ "$part" != "$name" ] && ! _gaia_keep_put_back "$part" "$name"; then
    if [ -e "$part" ] || [ -L "$part" ]; then
      printf 'a version of %s that another program saved is now %s\n' "$name" "$part" >&2
    fi
  fi
  if [ -n "$aside" ]; then rmdir "$aside" 2>/dev/null || true; fi
)

_gaia_keep_put_back() (
  held="$1"; name="$2"
  if [ -e "$name" ] || [ -L "$name" ]; then exit 1; fi
  if [ -f "$held" ] && [ ! -L "$held" ] && ln "$held" "$name" 2>/dev/null; then
    if [ "$held" -ef "$name" ]; then rm -f -- "${held:?}" 2>/dev/null || true; exit 0; fi
    exit 1
  fi
  # No hard links, or no ordinary file. Needs no space on the disk.
  mv -n -- "$held" "$name" 2>/dev/null || exit 1
  if [ -e "$held" ] || [ -L "$held" ]; then exit 1; fi
)

_gaia_keep_slice() (
  out="$1"; backup="$2"
  # Read all of it, so that the writer before the pipe never fails.
  new="$(cat)"
  if [ -L "$out" ] && [ ! -e "$out" ]; then
    printf '%s is a link without a target; nothing was written\n' "$out" >&2
    exit 1
  fi
  if [ ! -f "$out" ] || [ ! -s "$out" ]; then exit 0; fi
  first="${new%%$'\n'*}"
  IFS= read -r there < "$out" || true
  if [ "$first" != "$there" ]; then
    printf '%s exists and is no config slice; nothing was written. Name another file with --out\n' "$out" >&2
    exit 1
  fi
  # Hand edits cannot be told from an older slice: what differs is copied first.
  if printf '%s\n' "$new" | cmp -s - "$out"; then exit 0; fi
  copy="$(bash "$backup" "$out")" || exit 1
  printf '%s as it was: %s\n' "$out" "$copy" >&2
)
