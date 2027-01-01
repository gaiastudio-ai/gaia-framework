#!/usr/bin/env bash
# ci-regen-backup.sh — copy a generated CI workflow file to .gaia-backup/.
#
# Usage: ci-regen-backup.sh <ci-file-path>
#
# Creates `.gaia-backup/{basename}-{ISO-8601-timestamp}/` at the project root
# (current working directory) and copies the workflow file into it preserving
# the original filename. Every call has a folder of its own (a second one in the
# same second ends in -2), and the copy is compared with the file. The original file is NOT moved or modified — the
# caller decides whether to replace it with the regenerated content.
#
# Stdout: relative path of the created backup directory.
# Exit:   0 on success, non-zero on missing source / write failure.
#

set -euo pipefail
LC_ALL=C
export LC_ALL

src="${1:-}"
if [ -z "$src" ]; then
  echo "ci-regen-backup.sh: missing source file argument" >&2
  exit 64
fi
if [ ! -f "$src" ]; then
  echo "ci-regen-backup.sh: source file not found: $src" >&2
  exit 1
fi

base="$(basename "$src")"
ts="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
# Filename-safe timestamp: keep colons (ISO-8601 format). The grep in tests
# permits both colons and bare digits.
backup_dir=".gaia-backup/${base}-${ts}"

mkdir -p .gaia-backup
# mkdir without -p fails when the name exists, so no copy replaces another one.
stem="$backup_dir"
n=1
until mkdir -- "$backup_dir" 2>/dev/null; do
  if [ ! -e "$backup_dir" ] && [ ! -L "$backup_dir" ]; then
    echo "ci-regen-backup.sh: no folder can be made in .gaia-backup" >&2
    exit 1
  fi
  n=$((n + 1))
  backup_dir="$stem-$n"
done
if ! cp -- "$src" "$backup_dir/$base" || ! cmp -s -- "$src" "$backup_dir/$base"; then
  rm -f -- "${backup_dir:?}/${base:?}"
  rmdir -- "$backup_dir" 2>/dev/null || true
  echo "ci-regen-backup.sh: $src could not be copied completely" >&2
  exit 1
fi

printf '%s\n' "$backup_dir"
