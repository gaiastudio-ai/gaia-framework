#!/usr/bin/env bats
# auto-rename-migration.bats — E98-S5 (FR-519, ADR-114 §(f), SR-84, TC-ARM-1..5)

load 'test_helper.bash'

setup() {
  common_setup
  PLUGIN_DIR="$( cd "$BATS_TEST_DIRNAME/.." && pwd )"
  MIGRATE="$PLUGIN_DIR/scripts/lib/auto-rename-migration.sh"
  PROJECT_ROOT="$TEST_TMP/project"
  WORKDIR="$PROJECT_ROOT/.github/workflows"
  MEMORY="$PROJECT_ROOT/.gaia/memory"
  mkdir -p "$WORKDIR" "$MEMORY"
}

teardown() { common_teardown; }

# ---------- TC-ARM-1: Y-branch (rename to gaia-*.yml + scaffold overlays) ----------

@test "Y-branch renames ci.yml to gaia-ci.yml and scaffolds overlay stubs" {
  printf 'name: ci\non: [push]\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps: [{run: echo build}]\n' > "$WORKDIR/ci.yml"
  # Non-interactive Y-branch via the documented per-file decision env var
  run env GAIA_MIGRATE_DECISION_ci_yml=y bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -eq 0 ]
  [ -f "$WORKDIR/gaia-ci.yml" ]
  [ ! -f "$WORKDIR/ci.yml" ]
  [ -f "$WORKDIR/gaia-ci.user-jobs.yml" ]
  [ -f "$WORKDIR/gaia-ci.user-steps.yml" ]
  # Overlay stubs document the empty-skeleton shape
  grep -q '^jobs:' "$WORKDIR/gaia-ci.user-jobs.yml"
  grep -q 'steps_before_gaia:' "$WORKDIR/gaia-ci.user-steps.yml"
  grep -q 'steps_after_gaia:' "$WORKDIR/gaia-ci.user-steps.yml"
}

# ---------- TC-ARM-2: N-branch (rename to user-*.yml, no overlays, byte-identical) ----------

@test "N-branch renames ci.yml to user-ci.yml with no overlays + byte-identical content" {
  printf 'name: ci\non: [push]\njobs:\n  build:\n    runs-on: ubuntu-latest\n    steps: [{run: echo build}]\n' > "$WORKDIR/ci.yml"
  pre_sha=$(shasum -a 256 "$WORKDIR/ci.yml" | awk '{print $1}')
  run env GAIA_MIGRATE_DECISION_ci_yml=n bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -eq 0 ]
  [ -f "$WORKDIR/user-ci.yml" ]
  [ ! -f "$WORKDIR/ci.yml" ]
  [ ! -f "$WORKDIR/user-ci.user-jobs.yml" ]
  [ ! -f "$WORKDIR/user-ci.user-steps.yml" ]
  post_sha=$(shasum -a 256 "$WORKDIR/user-ci.yml" | awk '{print $1}')
  [ "$pre_sha" = "$post_sha" ]
}

# ---------- TC-ARM-3: S-branch (skip-all + .config-stale) ----------

@test "S-branch leaves file unchanged + writes .gaia/memory/.config-stale" {
  printf 'name: ci\non: [push]\n' > "$WORKDIR/ci.yml"
  pre_sha=$(shasum -a 256 "$WORKDIR/ci.yml" | awk '{print $1}')
  run env GAIA_MIGRATE_DECISION_ci_yml=s bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration 2>&1"
  [ "$status" -eq 0 ]
  [ -f "$WORKDIR/ci.yml" ]
  [ ! -f "$WORKDIR/gaia-ci.yml" ]
  [ ! -f "$WORKDIR/user-ci.yml" ]
  post_sha=$(shasum -a 256 "$WORKDIR/ci.yml" | awk '{print $1}')
  [ "$pre_sha" = "$post_sha" ]
  [ -f "$MEMORY/.config-stale" ]
  grep -q 'originating_skill\|deferred' "$MEMORY/.config-stale"
  grep -qiE 'warn|deferred|stale' <<<"$output"
}

# ---------- TC-ARM-4: idempotent (already-prefixed files skip the prompt) ----------

@test "idempotent — already gaia-prefixed files do not re-fire the prompt" {
  printf 'name: ci\non: [push]\n' > "$WORKDIR/gaia-ci.yml"
  printf 'name: deploy\non: [push]\n' > "$WORKDIR/user-deploy.yml"
  # No decision env vars set; if the migration tried to fire, it would HALT
  run bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -eq 0 ]
  [ -f "$WORKDIR/gaia-ci.yml" ]
  [ -f "$WORKDIR/user-deploy.yml" ]
  grep -qiE 'no migration|already|skip' <<<"$output" || true
}

# ---------- TC-ARM-5: backup created with byte-identical content + sha256 verified ----------

@test "backup directory contains byte-identical original (sha256 match)" {
  printf 'name: ci\non: [push]\njobs:\n  build: {runs-on: ubuntu-latest, steps: [{run: echo build}]}\n' > "$WORKDIR/ci.yml"
  pre_sha=$(shasum -a 256 "$WORKDIR/ci.yml" | awk '{print $1}')
  run env GAIA_MIGRATE_DECISION_ci_yml=y bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -eq 0 ]
  # Find the backup directory under .gaia-backup/ci-regen-*/
  local backup_dir
  backup_dir=$(find "$PROJECT_ROOT/.gaia-backup" -maxdepth 1 -type d -name 'ci-regen-*' | head -1)
  [ -n "$backup_dir" ]
  [ -f "$backup_dir/ci.yml" ]
  bak_sha=$(shasum -a 256 "$backup_dir/ci.yml" | awk '{print $1}')
  [ "$pre_sha" = "$bak_sha" ]
  # Permissions check (0755 dir, 0644 file).
  # macOS uses `stat -f '%Lp'`, Linux uses `stat -c '%a'` — and stat -f on
  # Linux returns success with garbage, so we probe macOS form first
  # explicitly and fall back to Linux form only if it parsed cleanly.
  local dir_mode file_mode
  if stat --version >/dev/null 2>&1; then
    # GNU coreutils stat (Linux)
    dir_mode=$(stat -c '%a' "$backup_dir")
    file_mode=$(stat -c '%a' "$backup_dir/ci.yml")
  else
    # BSD stat (macOS)
    dir_mode=$(stat -f '%Lp' "$backup_dir")
    file_mode=$(stat -f '%Lp' "$backup_dir/ci.yml")
  fi
  # Strip leading sticky/setuid/setgid bits (e.g., "2755" → "755") for
  # comparison so we only assert the user/group/other triplet.
  dir_mode="${dir_mode: -3}"
  file_mode="${file_mode: -3}"
  [ "$dir_mode" = "755" ] || { echo "dir_mode='$dir_mode' (expected 755)" >&2; return 1; }
  [ "$file_mode" = "644" ] || { echo "file_mode='$file_mode' (expected 644)" >&2; return 1; }
}

# ---------- AC6: SR-84 non-interactive HALT ----------

@test "non-interactive run without flags HALTs with canonical message" {
  printf 'name: ci\non: [push]\n' > "$WORKDIR/ci.yml"
  # No GAIA_MIGRATE_DECISION_*, no --force, no GAIA_MIGRATE_ALLOW_FORCE
  # GAIA_NONINTERACTIVE=1 simulates the substrate's non-interactive detection
  run env -u GAIA_MIGRATE_DECISION_ci_yml GAIA_NONINTERACTIVE=1 bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -ne 0 ]
  grep -q 'HALT' <<<"$output"
  grep -qE 'force|GAIA_MIGRATE_ALLOW_FORCE' <<<"$output"
}

@test "force alone (without env-var) still HALTs" {
  printf 'name: ci\non: [push]\n' > "$WORKDIR/ci.yml"
  run env -u GAIA_MIGRATE_DECISION_ci_yml -u GAIA_MIGRATE_ALLOW_FORCE GAIA_NONINTERACTIVE=1 \
    bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration --force"
  [ "$status" -ne 0 ]
  grep -qE 'SR-84|GAIA_MIGRATE_ALLOW_FORCE' <<<"$output"
}

@test "env-var alone (without --force) still HALTs" {
  printf 'name: ci\non: [push]\n' > "$WORKDIR/ci.yml"
  run env -u GAIA_MIGRATE_DECISION_ci_yml GAIA_NONINTERACTIVE=1 GAIA_MIGRATE_ALLOW_FORCE=1 \
    bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -ne 0 ]
  grep -qE 'SR-84|--force' <<<"$output"
}

@test "force AND env-var together succeed" {
  printf 'name: ci\non: [push]\n' > "$WORKDIR/ci.yml"
  # When dual flags pass, the migration falls back to a default decision
  # (skip-all) since no GAIA_MIGRATE_DECISION_* is set — but it MUST NOT HALT
  # on SR-84.
  run env -u GAIA_MIGRATE_DECISION_ci_yml GAIA_NONINTERACTIVE=1 GAIA_MIGRATE_ALLOW_FORCE=1 \
    bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration --force"
  [ "$status" -eq 0 ]
}

# ---------- Source-guard ----------

@test "source-guard: double-source is idempotent" {
  run bash -c "source '$MIGRATE' && source '$MIGRATE' && declare -F gaia_auto_rename_migration >/dev/null && echo OK"
  [ "$status" -eq 0 ]
  [ "$output" = "OK" ]
}

# ---------- No-op when .github/workflows/ has no candidate files ----------

@test "no-op: empty workflows directory exits 0 silently" {
  run bash -c "source '$MIGRATE' && PROJECT_ROOT='$PROJECT_ROOT' gaia_auto_rename_migration"
  [ "$status" -eq 0 ]
}

# ---------- every workflow file is a candidate, or named as left alone ----------

# _migrate [NAME=VALUE...] — one run of the helper, messages included.
_migrate() {
  run env "$@" PROJECT_ROOT="$PROJECT_ROOT" bash -c "source '$MIGRATE' && gaia_auto_rename_migration 2>&1"
}

@test "a workflow whose name starts with a dot is a candidate" {
  printf 'on: push\n' > "$WORKDIR/.ci.yml"
  _migrate
  [ "$status" -eq 0 ]
  [[ "$output" == *"deferred migration for .ci.yml"* ]] || return 1
  _migrate GAIA_MIGRATE_DECISION__ci_yml=n
  [ "$status" -eq 0 ]
  [ -f "$WORKDIR/user-.ci.yml" ]
  [ ! -e "$WORKDIR/.ci.yml" ]
}

@test "a workflow with a space in its name takes a decision" {
  printf 'on: push\n' > "$WORKDIR/my ci.yml"
  _migrate GAIA_MIGRATE_DECISION_my_ci_yml=n
  [ "$status" -eq 0 ]
  [ -f "$WORKDIR/user-my ci.yml" ]
}

@test "files the migration does not rename are named and stay as they are" {
  printf 'on: push\n' > "$WORKDIR/a.yaml"
  printf 'on: push\n' > "$WORKDIR/B.YML"
  printf 'on: push\n' > "$WORKDIR/$(printf 'n\nl.yml')"
  printf 'on: push\n' > "$TEST_TMP/target.yml"
  ln -s "$TEST_TMP/target.yml" "$WORKDIR/l.yml"
  mkdir "$WORKDIR/d.yml"
  _migrate GAIA_MIGRATE_DECISION_l_yml=y GAIA_MIGRATE_DECISION_a_yaml=y GAIA_MIGRATE_DECISION_d_yml=y
  [ "$status" -eq 0 ]
  [[ "$output" == *"not renamed: a.yaml (extension .yaml)"* ]] || return 1
  [[ "$output" == *"not renamed: B.YML (extension not in lower case)"* ]] || return 1
  [[ "$output" == *"not renamed: l.yml (a link)"* ]] || return 1
  [[ "$output" == *"not renamed: d.yml (a folder)"* ]] || return 1
  [[ "$output" == *"not renamed: n l.yml (line break in its name)"* ]] || return 1
  [ -L "$WORKDIR/l.yml" ]
  [ -d "$WORKDIR/d.yml" ]
  [ -f "$WORKDIR/a.yaml" ]
  [ -f "$WORKDIR/B.YML" ]
  [ -f "$WORKDIR/$(printf 'n\nl.yml')" ]
  [ ! -e "$PROJECT_ROOT/.gaia-backup" ]
}

@test "nothing in a linked workflows folder is renamed" {
  printf 'on: push\n' > "$WORKDIR/ci.yml"
  mv "$WORKDIR" "$TEST_TMP/elsewhere"
  ln -s "$TEST_TMP/elsewhere" "$WORKDIR"
  _migrate GAIA_MIGRATE_DECISION_ci_yml=n
  [ "$status" -eq 0 ]
  [[ "$output" == *"not renamed: ci.yml (a link)"* ]] || return 1
  [ -f "$TEST_TMP/elsewhere/ci.yml" ]
}

@test "files with the prefix user- or gaia- are not named again" {
  printf 'on: push\n' > "$WORKDIR/user-a.yaml"
  printf 'on: push\n' > "$WORKDIR/gaia-b.yaml"
  _migrate
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "a workflow folder that cannot be read stops the migration with a message" {
  printf 'on: push\n' > "$WORKDIR/ci.yml"
  chmod 300 "$WORKDIR"
  _migrate
  chmod 700 "$WORKDIR"
  # root reads every folder.
  [ "$(id -u)" -ne 0 ] || { [[ "$output" == *"deferred migration for ci.yml"* ]]; return; }
  [ "$status" -eq 1 ]
  [[ "$output" == *"$WORKDIR cannot be read"* ]] || return 1
}

# ---------- a rename never costs a file ----------
#
# These tests run on file systems that tell capital and small letters apart and
# on file systems that do not. A test for which that matters finds it out itself.

_ignores_case() {
  local yes=1
  : > "$TEST_TMP/case-probe"
  [ -e "$TEST_TMP/CASE-PROBE" ] && yes=0
  rm -f "$TEST_TMP/case-probe"
  return "$yes"
}

# _state DIR — every entry below DIR with its kind, link target and content.
_state() {
  ( cd "$1" && find . -print | LC_ALL=C sort | while IFS= read -r e; do
      if [ -L "$e" ]; then printf 'link %s -> %s\n' "$e" "$(readlink "$e")"
      elif [ -d "$e" ]; then printf 'folder %s\n' "$e"
      else printf 'file %s: %s\n' "$e" "$(cksum < "$e")"
      fi
    done )
}

# _names — the entries of the workflow folder in one line.
_names() { ( cd "$WORKDIR" && find . ! -name . -print | sed 's|^\./||' | LC_ALL=C sort | tr '\n' ' ' ); }

# _fresh — an empty project.
_fresh() { rm -rf "$PROJECT_ROOT"; mkdir -p "$WORKDIR" "$MEMORY"; }

# _stub NAME BODY — a command that is found before the real one.
_stub() {
  mkdir -p "$TEST_TMP/stub"
  printf '#!/bin/sh\n%s\n' "$2" > "$TEST_TMP/stub/$1"
  chmod +x "$TEST_TMP/stub/$1"
}

# _backup_holds NAME TEXT — a backup folder holds NAME with TEXT, and every sum
# in its list is right.
_backup_holds() {
  local d
  for d in "$PROJECT_ROOT"/.gaia-backup/ci-regen-*; do
    [ -f "$d/$1" ] && [ "$(cat "$d/$1")" = "$2" ] || continue
    ( cd "$d" && grep -q "  $1\$" .sha256-manifest && shasum -a 256 -c .sha256-manifest ) >/dev/null 2>&1 && return 0
  done
  echo "no checked backup of $1 with '$2'" >&2
  return 1
}

# _plant KIND NAME — something that is in the way.
_plant() {
  case "$1" in
    file)     echo OLD > "$WORKDIR/$2" ;;
    folder)   mkdir "$WORKDIR/$2"; echo OLD > "$WORKDIR/$2/inside" ;;
    link)     echo OLD > "$PROJECT_ROOT/outside.yml"; ln -s ../../outside.yml "$WORKDIR/$2" ;;
    dangling) ln -s nowhere "$WORKDIR/$2" ;;
  esac
}

# _stays DECISION KIND NAME — with NAME in the way nothing at all is changed,
# and the message names both files.
_stays() {
  local before
  _fresh
  echo NEW > "$WORKDIR/ci.yml"
  _plant "$2" "$3"
  before="$(_state "$PROJECT_ROOT")"
  _migrate GAIA_MIGRATE_DECISION_ci_yml="$1"
  [ "$(_state "$PROJECT_ROOT")" = "$before" ] || { echo "changed: $*" >&2; _state "$PROJECT_ROOT" >&2; return 1; }
  [ "$status" -ne 0 ] || { echo "exit 0: $*" >&2; return 1; }
  [[ "$output" == *"NAME TAKEN: ci.yml "*"$3"* ]] || { echo "message: $*: $output" >&2; return 1; }
}

@test "n: anything called user-ci.yml keeps ci.yml from being renamed" {
  local kind
  for kind in file folder link dangling; do _stays n "$kind" user-ci.yml; done
}

@test "y: anything with the name of the workflow or of an overlay file does the same" {
  local kind name
  for kind in file folder link dangling; do
    for name in gaia-ci.yml gaia-ci.user-jobs.yml gaia-ci.user-steps.yml; do
      _stays y "$kind" "$name"
    done
  done
}

@test "a workflow whose name starts with a dot is not written over its prefixed twin" {
  local decision prefix before
  for decision in n:user- y:gaia-; do
    prefix="${decision#*:}"
    _fresh
    echo NEW > "$WORKDIR/.ci.yml"
    echo OLD > "$WORKDIR/$prefix.ci.yml"
    before="$(_state "$PROJECT_ROOT")"
    _migrate GAIA_MIGRATE_DECISION__ci_yml="${decision%%:*}"
    [ "$(_state "$PROJECT_ROOT")" = "$before" ]
    [ "$status" -eq 3 ]
    [[ "$output" == *"NAME TAKEN: .ci.yml cannot become $prefix.ci.yml"* ]] || return 1
  done
}

@test "a name that differs only in capital and small letters is taken" {
  _stays n file user-CI.yml
  _stays n dangling User-Ci.YML
  _stays y file gaia-CI.yml
  _stays y file GAIA-ci.user-steps.YML
}

@test "letters outside ASCII: capital and small are one name, two forms where the disk says so" {
  local small capital other
  small="$(printf 'user-\303\244.yml')"; capital="$(printf 'user-\303\204.yml')"
  other="$(printf 'user-a\314\210.yml')"
  echo NEW > "$WORKDIR/$(printf '\303\244.yml')"
  echo OLD > "$WORKDIR/$capital"
  _migrate GAIA_MIGRATE_DECISION____yml=n
  [ "$status" -ne 0 ]
  [[ "$output" == *"NAME TAKEN"*"$capital"* ]] || return 1
  [ "$(cat "$WORKDIR/$capital")" = OLD ]

  _fresh
  echo NEW > "$WORKDIR/$(printf '\303\244.yml')"
  echo OLD > "$WORKDIR/$other"
  if [ -e "$WORKDIR/$small" ]; then
    _migrate GAIA_MIGRATE_DECISION____yml=n
    [ "$status" -ne 0 ]
    # The entry is named as it is written on the disk.
    [[ "$output" == *"NAME TAKEN"*"$other exists"* ]] || return 1
    [ "$(cat "$WORKDIR/$(printf '\303\244.yml')")" = NEW ]
  else
    _migrate GAIA_MIGRATE_DECISION____yml=n
    [ "$status" -eq 0 ]
    [ "$(cat "$WORKDIR/$small")" = NEW ]
  fi
  [ "$(cat "$WORKDIR/$other")" = OLD ]
}

@test "two files of one run never get one name" {
  echo small > "$WORKDIR/ci.yml"
  if _ignores_case; then
    # Only one of the two can exist here.
    [ -e "$WORKDIR/CI.yml" ]
    _migrate GAIA_MIGRATE_DECISION_ci_yml=n
    [ "$status" -eq 0 ]
    [ "$(cat "$WORKDIR/user-ci.yml")" = small ]
  else
    echo capital > "$WORKDIR/CI.yml"
    _migrate GAIA_MIGRATE_DECISION_ci_yml=n GAIA_MIGRATE_DECISION_CI_yml=n
    [ "$status" -ne 0 ]
    [ "$(_names)" = "ci.yml user-CI.yml " ]
    [ "$(cat "$WORKDIR/ci.yml")" = small ]
    [ "$(cat "$WORKDIR/user-CI.yml")" = capital ]
    [[ "$output" == *"NAME TAKEN: ci.yml "*"user-CI.yml"*"CI.yml in this run"* ]] || return 1

    # Two free names that are offered in one run differ in more than case.
    _fresh
    echo small > "$WORKDIR/ci.yml"; echo capital > "$WORKDIR/CI.yml"; echo OLD > "$WORKDIR/user-ci.yml"
    _migrate
    [[ "$output" == *"=user-CI-2.yml)"*"=user-ci-3.yml)"* ]] || return 1
  fi
}

@test "a new name that is an overlay name of another file of the run is taken" {
  echo one > "$WORKDIR/a.user-jobs.yml"
  echo two > "$WORKDIR/a.yml"
  _migrate GAIA_MIGRATE_DECISION_a_user_jobs_yml=y GAIA_MIGRATE_DECISION_a_yml=y
  [ "$status" -ne 0 ]
  [ "$(cat "$WORKDIR/gaia-a.user-jobs.yml")" = one ]
  [ "$(cat "$WORKDIR/a.yml")" = two ]
  [ ! -e "$WORKDIR/gaia-a.yml" ]
  [ ! -e "$WORKDIR/gaia-a.user-steps.yml" ]
}

@test "a run without decisions names what is taken, for both prefixes, and renames nothing" {
  local before
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/user-CI.yml"
  echo OLD > "$WORKDIR/user-ci-2.yml"
  echo OLD > "$WORKDIR/gaia-ci.user-jobs.yml"
  before="$(_state "$WORKDIR")"
  _migrate
  [ "$status" -ne 0 ]
  [ "$(_state "$WORKDIR")" = "$before" ]
  [ ! -e "$PROJECT_ROOT/.gaia-backup" ]
  [[ "$output" == *"NAME TAKEN: ci.yml cannot become user-ci.yml: user-CI.yml "* ]] || return 1
  [[ "$output" == *"NAME TAKEN: ci.yml cannot become gaia-ci.yml: gaia-ci.user-jobs.yml "* ]] || return 1
  # A free name is offered for each, and the way to leave the file.
  [[ "$output" == *"GAIA_MIGRATE_NEW_NAME_ci_yml=user-ci-3.yml"* ]] || return 1
  [[ "$output" == *"GAIA_MIGRATE_NEW_NAME_ci_yml=gaia-ci-2.yml"* ]] || return 1
  [[ "$output" == *"GAIA_MIGRATE_DECISION_ci_yml=s"* ]] || return 1
  [[ "$output" == *"deferred migration for ci.yml"* ]] || return 1
}

@test "a run without decisions names only the prefix that is taken" {
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/gaia-ci.yml"
  _migrate
  [ "$status" -ne 0 ]
  [[ "$output" == *"cannot become gaia-ci.yml"* ]] || return 1
  [[ "$output" != *"cannot become user-ci.yml"* ]] || return 1
}

@test "leaving a file whose new name is taken is an ordinary skip" {
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/user-ci.yml"
  _migrate GAIA_MIGRATE_DECISION_ci_yml=s
  [ "$status" -eq 0 ]
  [ "$(_names)" = "ci.yml user-ci.yml " ]
  [[ "$output" == *"NAME TAKEN"* ]] || return 1
  [ -f "$MEMORY/.config-stale" ]
}

@test "another new name is used, with overlay files named after it" {
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/user-ci.yml"
  _migrate GAIA_MIGRATE_DECISION_ci_yml=n GAIA_MIGRATE_NEW_NAME_ci_yml="user-my own.yml"
  [ "$status" -eq 0 ]
  [ "$(_names)" = "user-ci.yml user-my own.yml " ]
  [ "$(cat "$WORKDIR/user-my own.yml")" = NEW ]
  [ "$(cat "$WORKDIR/user-ci.yml")" = OLD ]
  _backup_holds ci.yml NEW

  _fresh
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/gaia-ci.yml"
  _migrate GAIA_MIGRATE_DECISION_ci_yml=y GAIA_MIGRATE_NEW_NAME_ci_yml=gaia-x.yml
  [ "$status" -eq 0 ]
  [ "$(_names)" = "gaia-ci.yml gaia-x.user-jobs.yml gaia-x.user-steps.yml gaia-x.yml " ]
  [ "$(cat "$WORKDIR/gaia-x.yml")" = NEW ]
  [ "$(cat "$WORKDIR/gaia-ci.yml")" = OLD ]
}

# _refused DECISION NAME REASON — NAME is not accepted and nothing changes.
_refused() {
  local before
  before="$(_state "$PROJECT_ROOT")"
  _migrate GAIA_MIGRATE_DECISION_ci_yml="$1" GAIA_MIGRATE_NEW_NAME_ci_yml="$2"
  [ "$status" -ne 0 ] || { echo "exit 0: $2" >&2; return 1; }
  [ "$(_state "$PROJECT_ROOT")" = "$before" ] || { echo "changed: $2" >&2; return 1; }
  [[ "$output" == *": ci.yml cannot become "* && "$output" == *"$3"* ]] || { echo "message for $2: $output" >&2; return 1; }
}

@test "another new name that is taken or cannot be used is refused with the reason" {
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/user-x.yml"
  echo OLD > "$WORKDIR/gaia-y.user-steps.yml"
  _refused n user-X.yml "NAME TAKEN"
  _refused y gaia-y.yml "NAME TAKEN"
  _refused n gaia-ci.yml "does not begin with user-"
  _refused y user-ci.yml "does not begin with gaia-"
  _refused n user-ci.yaml "does not end in .yml"
  _refused n user-ci "does not end in .yml"
  _refused n user-.yml "nothing between"
  _refused y gaia-.yml "nothing between"
  _refused n user-../ci.yml "slash"
  _refused n user-a/b.yml "slash"
  _refused n "$(printf 'user-a\nb.yml')" "control character"
  _refused n "$(printf 'user-a\tb.yml')" "control character"
}

@test "one taken name does not stop the other files; it is named at the end" {
  printf 'A\n' > "$WORKDIR/a.yml"
  printf 'B\n' > "$WORKDIR/b.yml"
  printf 'C\n' > "$WORKDIR/c.yml"
  echo OLD > "$WORKDIR/user-b.yml"
  _migrate GAIA_MIGRATE_DECISION_a_yml=n GAIA_MIGRATE_DECISION_b_yml=n GAIA_MIGRATE_DECISION_c_yml=y
  [ "$status" -ne 0 ]
  [ "$(_names)" = "b.yml gaia-c.user-jobs.yml gaia-c.user-steps.yml gaia-c.yml user-a.yml user-b.yml " ]
  [ "$(cat "$WORKDIR/b.yml")$(cat "$WORKDIR/user-b.yml")" = BOLD ]
  # Said before the first rename, and once more in the last line.
  [[ "$output" == *"NAME TAKEN: b.yml"*"a.yml → user-a.yml"* ]] || return 1
  [[ "${lines[$((${#lines[@]} - 1))]}" == *"NOT RENAMED"*"b.yml"* ]] || return 1
  _backup_holds a.yml A
  _backup_holds c.yml C
}

@test "two runs in the same second have a backup folder each" {
  echo FIRST > "$WORKDIR/ci.yml"
  run env PROJECT_ROOT="$PROJECT_ROOT" GAIA_MIGRATE_DECISION_ci_yml=n GAIA_MIGRATE_DECISION_b_yml=n bash -c "
    source '$MIGRATE'; _gaia_arm_timestamp() { echo SAME; }
    gaia_auto_rename_migration; one=\$?
    mv '$WORKDIR/user-ci.yml' '$WORKDIR/user-old.yml'; echo SECOND > '$WORKDIR/ci.yml'
    gaia_auto_rename_migration; echo \"exits \$one \$?\""
  [[ "$output" == *"exits 0 0"* ]] || return 1
  [ "$(find "$PROJECT_ROOT/.gaia-backup" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')" = 2 ]
  _backup_holds ci.yml FIRST
  _backup_holds ci.yml SECOND
}

# _not_renamed REASON [NAME=VALUE...] — the backup or the rename fails: every
# file is as before, no stub stays behind, the reason is told, the exit is not 0.
_not_renamed() {
  local reason="$1" d before; shift
  for d in n y; do
    before="$(_state "$WORKDIR")"
    _migrate GAIA_MIGRATE_DECISION_ci_yml="$d" "$@"
    [ "$(_state "$WORKDIR")" = "$before" ] || { echo "changed with $d: $(_names)" >&2; return 1; }
    [ "$status" -ne 0 ] || { echo "exit 0 with $d" >&2; return 1; }
    [[ "$output" == *"$reason"* ]] || { echo "message with $d: $output" >&2; return 1; }
    [[ "$output" != *"ci.yml →"* ]] || { echo "success reported with $d" >&2; return 1; }
  done
}

@test "without shasum nothing is renamed" {
  local c
  mkdir "$TEST_TMP/tools"
  for c in bash env date tr cat ln rm rmdir chmod mkdir install basename dirname awk ls mv cp cmp; do
    ln -s "$(command -v "$c")" "$TEST_TMP/tools/$c"
  done
  echo NEW > "$WORKDIR/ci.yml"
  _not_renamed shasum PATH="$TEST_TMP/tools"
}

@test "a backup that differs from the file stops the rename" {
  _stub shasum 'printf "%064d  -\n" "$$"'
  echo NEW > "$WORKDIR/ci.yml"
  _not_renamed "backup sha256 mismatch" PATH="$TEST_TMP/stub:$PATH"
}

@test "a backup that cannot be written stops the rename" {
  echo NEW > "$WORKDIR/ci.yml"
  echo mine > "$PROJECT_ROOT/.gaia-backup"
  _not_renamed "no backup folder can be made"
  [ "$(cat "$PROJECT_ROOT/.gaia-backup")" = mine ]
}

@test "one file without a backup does not stop the others" {
  # The sums of the second file cannot be made.
  _stub shasum 'shift 2; if cat "$@" | grep -q BAD; then exit 1; fi; printf "%064d  -\n" 0'
  printf 'A\n' > "$WORKDIR/a.yml"
  printf 'BAD\n' > "$WORKDIR/b.yml"
  printf 'C\n' > "$WORKDIR/c.yml"
  _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_a_yml=n \
    GAIA_MIGRATE_DECISION_b_yml=n GAIA_MIGRATE_DECISION_c_yml=n
  [ "$status" -ne 0 ]
  [ "$(_names)" = "b.yml user-a.yml user-c.yml " ]
}

@test "a name that is taken only after the check is not written over" {
  # Another program makes the file while the backup is checked.
  local real; real="$(command -v shasum)"
  _stub shasum "for n in user-ci.yml gaia-ci.user-steps.yml; do echo LATE > '$WORKDIR/'\$n; done; exec '$real' \"\$@\""
  echo NEW > "$WORKDIR/ci.yml"
  local d
  for d in n y; do
    _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml="$d"
    [ "$status" -ne 0 ]
    [ "$(_names)" = "ci.yml gaia-ci.user-steps.yml user-ci.yml " ]
    [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
    [ "$(cat "$WORKDIR/user-ci.yml")" = LATE ]
    [ "$(cat "$WORKDIR/gaia-ci.user-steps.yml")" = LATE ]
    rm -f "$WORKDIR/user-ci.yml" "$WORKDIR/gaia-ci.user-steps.yml"
  done
}

@test "a name that differs in case and is taken after the check is found as well" {
  local real; real="$(command -v shasum)"
  _stub shasum "echo LATE > '$WORKDIR/user-CI.yml'; exec '$real' \"\$@\""
  echo NEW > "$WORKDIR/ci.yml"
  _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml=n
  [ "$status" -ne 0 ]
  [ "$(_names)" = "ci.yml user-CI.yml " ]
  [ "$(cat "$WORKDIR/ci.yml")$(cat "$WORKDIR/user-CI.yml")" = NEWLATE ]
}

@test "a name that is taken in the very last moment is not written over" {
  # The other program is faster than the rename itself.
  local real kind; real="$(command -v ln)"
  for kind in "echo LATE > '$WORKDIR/user-ci.yml'" "ln -s nowhere '$WORKDIR/user-ci.yml'" \
              "mkdir '$WORKDIR/user-ci.yml'"; do
    _fresh
    echo NEW > "$WORKDIR/ci.yml"
    _stub ln "${kind/#ln/$real}; exec '$real' \"\$@\""
    _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml=n
    [ "$status" -ne 0 ]
    [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
    [[ "$output" == *"NAME TAKEN: ci.yml "*"user-ci.yml exists"* ]] || return 1
    [[ "$output" != *"ci.yml →"* ]] || return 1
    case "$kind" in
      echo*)  [ "$(cat "$WORKDIR/user-ci.yml")" = LATE ] ;;
      ln*)    [ "$(readlink "$WORKDIR/user-ci.yml")" = nowhere ] ;;
      mkdir*) [ -d "$WORKDIR/user-ci.yml" ]
              # No second name of the file is left in it.
              [ -z "$(ls -A "$WORKDIR/user-ci.yml")" ] ;;
    esac
  done
}

@test "a file system without hard links renames too" {
  _stub ln 'exit 1'
  printf 'NEW\n\n' > "$WORKDIR/ci.yml"
  local sum; sum="$(cksum < "$WORKDIR/ci.yml")"
  _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml=n
  [ "$status" -eq 0 ]
  [ "$(_names)" = "user-ci.yml " ]
  [ "$(cksum < "$WORKDIR/user-ci.yml")" = "$sum" ]
}

@test "a full disk during the rename leaves the file and no half of it" {
  # The first copies can still be written, the next one breaks off: the backup,
  # then for y the two stubs, then the workflow itself.
  _stub ln 'exit 1'
  _stub cat "n=\$(wc -l < '$TEST_TMP/count'); echo >> '$TEST_TMP/count'; if [ \$n -lt \$FULL ]; then exec $(command -v cat) \"\$@\"; fi; head -c 1; exit 1"
  echo NEW > "$WORKDIR/ci.yml"
  local d
  for d in n0 n1 y0 y1 y2 y3; do
    : > "$TEST_TMP/count"
    _migrate PATH="$TEST_TMP/stub:$PATH" FULL="${d#?}" GAIA_MIGRATE_DECISION_ci_yml="${d%?}"
    [ "$status" -ne 0 ]
    [ "$(wc -l < "$TEST_TMP/count" | tr -d ' ')" = "$((${d#?} + 1))" ]
    [ "$(_names)" = "ci.yml " ]
    [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
    [[ "$output" == *"NOT RENAMED"*"ci.yml"* ]] || return 1
  done
}

@test "an old name that cannot be removed is reported, and the content is not lost" {
  local d
  # The file cannot get its private name.
  _stub mv "case \"\$2\" in */ci.yml) exit 1 ;; esac; exec '$(command -v mv)' \"\$@\""
  echo NEW > "$WORKDIR/ci.yml"
  for d in n y; do
    _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml="$d"
    [ "$status" -ne 0 ]
    [ "$(_names)" = "ci.yml " ]
    [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
    [[ "$output" == *"NOT RENAMED"*"ci.yml"* ]] || return 1
    [[ "$output" != *"ci.yml →"* ]] || return 1
  done
  # Nothing can be removed: the rename is done, and the rest is named.
  _stub mv "exec '$(command -v mv)' \"\$@\""
  _stub rm 'exit 1'
  _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml=n
  [ "$status" -eq 0 ]
  [ "$(cat "$WORKDIR/user-ci.yml")" = NEW ]
  [ ! -e "$WORKDIR/ci.yml" ]
  [[ "$output" == *"could not be removed: $WORKDIR/ci.yml.gaia-rename."* ]] || return 1
}

@test "a version that is saved during the rename is not lost" {
  # before: right before the file gets its private name; after: right after;
  # both: each time; late: when the new name is there already.
  local when d real_mv real_ln f="$WORKDIR/ci.yml" new
  real_mv="$(command -v mv)"; real_ln="$(command -v ln)"
  for d in n y; do
    new="$WORKDIR/user-ci.yml"; if [ "$d" = y ]; then new="$WORKDIR/gaia-ci.yml"; fi
    for when in before after both late; do
      _fresh
      echo OLD > "$f"
      _stub mv "case \"\$2\" in '$f') case $when in before|both) echo V1 > '$f.new'; '$real_mv' -f '$f.new' '$f' ;; esac
        '$real_mv' \"\$@\" || exit 1
        case $when in after|both) echo V2 > '$f' ;; esac; exit 0 ;; esac; exec '$real_mv' \"\$@\""
      _stub ln "'$real_ln' \"\$@\" || exit 1; if [ $when = late ]; then echo V3 > '$f'; fi"
      _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml="$d"
      [ "$status" -eq 1 ] || { echo "$d $when: exit $status" >&2; return 1; }
      [[ "$output" == *"NOT RENAMED"*"ci.yml"* ]] || return 1
      _backup_holds ci.yml OLD
      case "$when" in
        before) [ "$(_names)" = "ci.yml " ]; [ "$(cat "$f")" = V1 ] ;;
        after)  [ "$(_names)" = "ci.yml " ]; [ "$(cat "$f")" = V2 ] ;;
        both)   [ "$(cat "$f")" = V2 ]
                [ ! -e "$new" ]
                [ "$(cat "$WORKDIR"/ci.yml.gaia-rename.*/ci.yml)" = V1 ]
                [[ "$output" == *"version in between is $(echo "$WORKDIR"/ci.yml.gaia-rename.*/ci.yml)"* ]] || return 1 ;;
        late)   [ "$(cat "$f")" = V3 ]
                [ "$(cat "$new")" = OLD ]
                [[ "$output" == *"both exist now"* ]] || return 1 ;;
      esac
    done
  done
}

@test "a copy that is not complete, or a link that leads elsewhere, is no rename" {
  echo NEW > "$WORKDIR/ci.yml"
  # No hard links, and the disk takes only half of the second copy without an error.
  _stub ln 'exit 1'
  _stub cat "n=\$(wc -l < '$TEST_TMP/count'); echo >> '$TEST_TMP/count'; if [ \$n -lt 1 ]; then exec $(command -v cat) \"\$@\"; fi; head -c 1"
  : > "$TEST_TMP/count"
  _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml=n
  [ "$status" -ne 0 ]
  [ "$(_names)" = "ci.yml " ]
  [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
  # The link is reported as made, but the name belongs to another file.
  _stub cat "exec '$(command -v cat)' \"\$@\""
  _stub ln "case \"\$2\" in */user-ci.yml) echo LATE > \"\$2\"; exit 0 ;; esac; exec '$(command -v ln)' \"\$@\""
  _migrate PATH="$TEST_TMP/stub:$PATH" GAIA_MIGRATE_DECISION_ci_yml=n
  [ "$status" -ne 0 ]
  [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
  [ "$(cat "$WORKDIR/user-ci.yml")" = LATE ]
}

@test "a backup whose list cannot be written stops the rename" {
  _stub mv "case \"\$*\" in *sha256-manifest*) exit 1 ;; esac; exec '$(command -v mv)' \"\$@\""
  echo NEW > "$WORKDIR/ci.yml"
  _not_renamed "the list of the backup cannot be written" PATH="$TEST_TMP/stub:$PATH"
}

@test "the offered name can be copied into a shell, whatever it holds" {
  local name line got
  cd "$TEST_TMP"
  for name in 'a$(touch hit).yml' 'b`touch hit`.yml' "c'; touch hit; '.yml" 'd e&touch hit.yml'; do
    _fresh
    echo NEW > "$WORKDIR/$name"
    echo OLD > "$WORKDIR/user-$name"
    echo OLD > "$WORKDIR/gaia-$name"
    _migrate
    [ "$status" -eq 3 ]
    while IFS= read -r line; do
      line="${line%), or leave}"
      got="$(bash -c "$line; printf %s \"\$${line%%=*}\"")"
      case "$got" in
        "user-${name%.yml}-2.yml"|"gaia-${name%.yml}-2.yml") ;;
        *) echo "$line gives $got" >&2; return 1 ;;
      esac
      [ ! -e hit ]
    done < <(grep -o 'GAIA_MIGRATE_NEW_NAME_.*), or leave' <<<"$output")
    [ -n "$got" ]
  done
}

@test "a workflow folder without write permission: nothing changes and the run says so" {
  echo NEW > "$WORKDIR/ci.yml"
  chmod 500 "$WORKDIR"
  if [ "$(id -u)" -eq 0 ]; then
    # root may write everywhere.
    _migrate GAIA_MIGRATE_DECISION_ci_yml=n
    chmod 700 "$WORKDIR"
    [ "$status" -eq 0 ]
    [ "$(cat "$WORKDIR/user-ci.yml")" = NEW ]
    return
  fi
  local rc=0
  _not_renamed "NOT RENAMED" || rc=$?
  chmod 700 "$WORKDIR"
  [ "$rc" -eq 0 ]
}

@test "the marker for skipped files is not written through a link or over a folder" {
  echo NEW > "$WORKDIR/ci.yml"
  echo mine > "$PROJECT_ROOT/notes.txt"
  ln -s ../../notes.txt "$MEMORY/.config-stale"
  _migrate GAIA_MIGRATE_DECISION_ci_yml=s
  [ "$status" -ne 0 ]
  [ "$(cat "$PROJECT_ROOT/notes.txt")" = mine ]
  [ -L "$MEMORY/.config-stale" ]
  [[ "$output" == *".config-stale"*"could not be written"* ]] || return 1
  [ "$(cat "$WORKDIR/ci.yml")" = NEW ]
  rm "$MEMORY/.config-stale"
  mkdir "$MEMORY/.config-stale"
  _migrate GAIA_MIGRATE_DECISION_ci_yml=s
  [ "$status" -ne 0 ]
  [[ "$output" == *"could not be written"* ]] || return 1
}

@test "the caller's shell options do not weaken the check" {
  local opts
  echo NEW > "$WORKDIR/ci.yml"
  echo OLD > "$WORKDIR/user-CI.yml"
  for opts in "set -f" "set -u" "set -C" "shopt -s failglob" "shopt -s nullglob" "GLOBIGNORE='*'" "IFS=-"; do
    run env PROJECT_ROOT="$PROJECT_ROOT" GAIA_MIGRATE_DECISION_ci_yml=n \
      bash -c "source '$MIGRATE'; $opts; gaia_auto_rename_migration 2>&1"
    [ "$status" -ne 0 ] || { echo "$opts" >&2; return 1; }
    [[ "$output" == *"NAME TAKEN"*"user-CI.yml"* ]] || { echo "$opts: $output" >&2; return 1; }
    [ "$(_names)" = "ci.yml user-CI.yml " ]
  done
}

@test "ordinary renames: the same messages, files and rights as ever" {
  local want
  printf 'A\n' > "$WORKDIR/a.yml"; chmod 0755 "$WORKDIR/a.yml"
  printf 'B\n' > "$WORKDIR/b.yml"; chmod 0600 "$WORKDIR/b.yml"
  printf 'C\n' > "$WORKDIR/c.yml"
  _migrate GAIA_MIGRATE_DECISION_a_yml=y GAIA_MIGRATE_DECISION_b_yml=n GAIA_MIGRATE_DECISION_c_yml=s
  [ "$status" -eq 0 ]
  want='auto-rename-migration.sh: a.yml → gaia-a.yml (Y-branch + overlay stubs scaffolded)
auto-rename-migration.sh:   a.yml as it was: BACKUP/a.yml
auto-rename-migration.sh: b.yml → user-b.yml (N-branch, no overlays)
auto-rename-migration.sh: WARNING: deferred migration for c.yml — .gaia/memory/.config-stale written'
  # The copy is named by its path in the project.
  want="${want/BACKUP/$(cd "$PROJECT_ROOT" && echo .gaia-backup/ci-regen-*)}"
  [ "$output" = "$want" ] || { echo "$output" >&2; return 1; }
  [ "$(_names)" = "c.yml gaia-a.user-jobs.yml gaia-a.user-steps.yml gaia-a.yml user-b.yml " ]
  [ -z "$(find "$WORKDIR" -name '*a*.yml' ! -perm 644)" ]
  [ -z "$(find "$WORKDIR" -name 'user-b.yml' ! -perm 644)" ]
  _backup_holds a.yml A
  _backup_holds b.yml B
}

@test "skill text, command page and changelog tell how another name reaches the helper" {
  local f root="$PLUGIN_DIR/../.."
  for f in "$PLUGIN_DIR/skills/gaia-ci-setup/SKILL.md" "$root/documentation/commands/gaia-config-ci.html" "$PLUGIN_DIR/CHANGELOG.md"; do
    grep -q 'GAIA_MIGRATE_NEW_NAME_' "$f"
    grep -qE 'NAME TAKEN|when a new name is taken' "$f"
    # What the backup does not hold.
    grep -qiE 'files that (were|are) in the way are not touched and not in (it|the backup)' "$f"
  done
}
