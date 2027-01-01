#!/usr/bin/env bats
# lock-file-packages.bats — a lock file counts as scanned only when every
# package in it is in the report of osv-scanner.
#
# The real adapter, evidence, packet and status scripts run; osv-scanner and
# docker are stand-ins. No network. A missing script fails the tests; nothing
# is skipped.

bats_require_minimum_version 1.5.0
load 'test_helper.bash'

oops() { printf 'FAIL: %s\n' "$*" >&2; return 1; }

# same <actual> <expected> <what>
same() {
  [ "$1" = "$2" ] && return 0
  printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$3" "$2" "$1" >&2
  return 1
}

# has <text> <part> <what>
has() {
  case "$1" in *"$2"*) return 0 ;; esac
  printf 'FAIL: %s\n  missing: %s\n  in: %s\n' "$3" "$2" "$1" >&2
  return 1
}

# lacks <text> <part> <what>
lacks() {
  case "$1" in *"$2"*) printf 'FAIL: %s\n  unwanted: %s\n  in: %s\n' "$3" "$2" "$1" >&2; return 1 ;; esac
  return 0
}

setup() {
  common_setup
  unset GAIA_WORKTREE_MODE GAIA_PARALLEL_EXECUTION GAIA_CUSTOM_DIR GAIA_SCANNER_RECORD_OUT IMPLEMENTATION_ARTIFACTS
  ADAPTER="$SCRIPTS_DIR/adapters/osv-scanner/run.sh"
  LIB="$SCRIPTS_DIR/lib/lock-file-packages.sh"
  EVIDENCE="$SCRIPTS_DIR/review-common/security/scanner-evidence.sh"
  STATUS_CMD="$SCRIPTS_DIR/review-common/security/scanner-evidence-status.sh"
  local f
  for f in "$ADAPTER" "$EVIDENCE" "$STATUS_CMD" "$SCRIPTS_DIR/review-packet-builder.sh"; do
    [ -f "$f" ] || oops "script under test is missing: $f"
  done

  W="$TEST_TMP/w"; ST="$W/stand-in"; REPO="$W/repo"
  KEY="E999-S1"
  STORY="$W/.gaia/artifacts/implementation-artifacts/epic-test/$KEY-a-story"
  mkdir -p "$ST/read" "$W/bin" "$REPO" "$W/.gaia/config" "$STORY"
  printf -- '---\nkey: "%s"\nstatus: review\n---\n# Story\n\n| Review | Status |\n|---|---|\n| Security Review | PASSED |\n' \
    "$KEY" > "$STORY/story.md"
  export PROJECT_ROOT="$W" CLAUDE_PROJECT_ROOT="$W" PROJECT_PATH="$W" GAIA_NO_PROJECT_WALKUP=1
  export PROJECT_CONFIG="$W/.gaia/config/project-config.yaml"
  printf 'project_name: t\ntools:\n  deps:\n    provider: osv-scanner\n' > "$PROJECT_CONFIG"
  git -C "$REPO" init -q
  LIST="$W/files.txt"
  : > "$LIST"
  _write_stand_in
  PATH="$W/bin:$PATH"; export PATH
}

teardown() { common_teardown; }

# The stand-in reports for a file of the project only what $ST/read names for
# it, and reads the other files, those the adapter wrote, in full. Set in $ST:
#   read/<path, / as %>  <name> <version> per line: what it reads of that file
#   bad                  names of packages with a vulnerability
#   ignored              names that a filter file takes out, when it lies beside
#   crash                with --no-call-analysis=all missing: crash
#   rest                 what a scan of other files does: crash, empty or slow
#   calls, rest-calls    the arguments of each scan
_write_stand_in() {
  { printf '#!/usr/bin/env bash\nS="%s"\nREPO="%s"\n' "$ST" "$REPO"; cat <<'SH'
ws=""; more=""
if [ "${0##*/}" = docker ]; then
  [ "$1" = kill ] && exit 0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      run|--rm|--network=none) shift ;;
      -v) case "$2" in *:/workspace:ro) ws="${2%:/workspace:ro}" ;; *:/gaia-more:ro) more="${2%:/gaia-more:ro}" ;; *) exit 99 ;; esac; shift 2 ;;
      *) shift 2; break ;;   # the image and the name of the tool
    esac
  done
fi
# _real <path as the scanner sees it>
_real() {
  case "$1" in
    /workspace|/workspace/*) printf '%s' "$ws${1#/workspace}" ;;
    /gaia-more/*) printf '%s' "$more${1#/gaia-more}" ;;
    /*) printf '%s' "$1" ;;
    *) printf '%s' "$PWD/$1" ;;
  esac
}
_packages() {
  local real rel; real="$(_real "$1")"
  case "$real" in
    "$REPO"/*) rel="${real#"$REPO"/}"; rel="${rel#./}"; cat "$S/read/$(printf '%s' "$rel" | tr / %)" 2>/dev/null ;;
    *.lock|*.json)
      case "$2" in
        package-lock.json) jq -r '.packages[] | "\(.name) \(.version)"' "$real" ;;
        renv.lock) jq -r '.Packages[] | select(.Repository == "CRAN") | "\(.Package) \(.Version)"' "$real" ;;
        poetry.lock) sed -n -e 's/^name = "\(.*\)"$/\1/p' -e 's/^version = "\(.*\)"$/\1/p' "$real" | paste -d ' ' - - ;;
        mix.lock) sed -n 's/^  "\([^"]*\)": {:hex, :[^,]*, "\([^"]*\)".*/\1 \2/p' "$real" ;;
      esac ;;
  esac
}
project=false; files=(); last=""; dirs=false; calls=default
for a in "$@"; do
  if [ "$dirs" = true ]; then
    while IFS= read -r f; do files+=("${f##*/} ${a%/}/${f#"$(_real "$a")"/}"); done < <(find "$(_real "$a")" -name .git -prune -o -type f -print | sort)
  elif [ "$a" = -- ]; then dirs=true; project=true
  elif [ "$a" = --no-call-analysis=all ]; then calls=off
  elif [ "$last" = --lockfile ]; then files+=("${a%%:*} ${a#*:}"); fi
  last="$a"
done
if [ "$project" = false ]; then
  case "${files[0]#* }" in
    /gaia-more/*|/*) case "${files[0]#* }" in /workspace/*) ;; *) rest=true ;; esac ;;
  esac
fi
if [ "${rest:-false}" = true ]; then
  printf '%s\n' "$*" >> "$S/rest-calls"
  case "$(cat "$S/rest" 2>/dev/null)" in
    crash) echo 'boom' >&2; exit 2 ;;
    empty) printf '{"results":[]}\n'; exit 0 ;;
    slow) sleep 20 3>&-; exit 0 ;;
  esac
else
  printf '%s\n' "$*" >> "$S/calls"
  if [ -f "$S/crash" ] && [ "$calls" = default ]; then echo 'internal error' >&2; exit 1; fi
fi
out="$S/out.$$"; : > "$out"
for f in "${files[@]}"; do
  path="${f#* }"; shown="$path"
  case "$path" in /*) ;; *) shown="$PWD/${path#./}" ;; esac
  n=0
  while read -r name version; do
    [ -n "$name" ] || continue
    n=$((n + 1)); bad=false
    if grep -qxF -- "$name" "$S/bad" 2>/dev/null; then
      bad=true
      if [ -f "$(dirname "$(_real "$path")")/osv-scanner.toml" ] && grep -qxF -- "$name" "$S/ignored" 2>/dev/null; then
        bad=false
        echo "Loaded filter from: $(dirname "$shown")/osv-scanner.toml" >&2
        echo 'Filtered 1 vulnerability from output' >&2
      fi
    fi
    jq -nc --arg p "$shown" --arg n "$name" --arg v "$version" --argjson bad "$bad" \
      '{p: $p, e: ({package: {name: $n, version: $v, ecosystem: "x"}} + (if $bad then {vulnerabilities: [{id: ("ID-" + $n), summary: "bad", database_specific: {severity: "HIGH"}}]} else {} end))}' >> "$out"
  done < <(_packages "$path" "${f%% *}")
  [ "$n" = 0 ] || printf 'Scanned %s file and found %s packages\n' "$shown" "$n" >&2
done
if [ ! -s "$out" ]; then echo 'No package sources found' >&2; rm -f "$out"; exit 128; fi
jq -sc '{results: (group_by(.p) | map({source: {path: .[0].p, type: "lockfile"}, packages: map(.e)}))}' "$out"
rc=0; ! grep -q '"ID-' "$out" || rc=1
rm -f "$out"; exit "$rc"
SH
  } > "$W/bin/osv-scanner"
  chmod +x "$W/bin/osv-scanner"
  cp "$W/bin/osv-scanner" "$W/bin/docker"
}

# _file <path> <what the scanner reads of it: "name version" lines>; the
# content comes from stdin. The file belongs to the story.
_file() {
  mkdir -p "$(dirname "$REPO/$1")"
  cat > "$REPO/$1"
  [ -z "${2:-}" ] || printf '%s\n' "$2" > "$ST/read/$(printf '%s' "$1" | tr / %)"
  printf '%s\n' "$1" >> "$LIST"
}

# _again: a fresh project.
_again() { rm -rf "${REPO:?}"/* "$ST"/*; mkdir -p "$ST/read"; : > "$LIST"; }

# _adapter [native|container] [more options]: sets ARC, FRAG, SCAN, AERR.
_adapter() {
  local mode="${1:-native}"; [ "$#" -eq 0 ] || shift
  [ "$mode" = native ] || set -- --runtime-profile container "$@"
  ARC=0; rm -f "$W/record.json"; : > "$W/frag.json"
  (cd "$REPO" && GAIA_SCANNER_RECORD_OUT="$W/record.json" bash "$ADAPTER" --input "$LIST" --output "$W/frag.json" "$@") \
    > /dev/null 2> "$W/adapter.err" || ARC=$?
  FRAG="$(cat "$W/frag.json")"; AERR="$(cat "$W/adapter.err")"
  SCAN="$(jq -c .scan "$W/record.json")"
}

_scan() { printf '%s' "$SCAN" | jq -r ".$1 | join(\"|\")"; }
_found() { printf '%s' "$FRAG" | jq -r '[.findings[].package] | sort | join(" ")'; }
_rest_calls() { [ -f "$ST/rest-calls" ] || { echo 0; return; }; wc -l < "$ST/rest-calls" | tr -d ' '; }

# _collect <run id>: the evidence. Sets ERC, EERR, M.
_collect() {
  git -C "$REPO" add -A
  git -C "$REPO" -c user.email=a@b -c user.name=a commit -qm x --allow-empty
  ERC=0
  bash "$EVIDENCE" --story "$KEY" --run-id "$1" --repo "$REPO" --file-list "$LIST" > /dev/null 2> "$W/ev.err" || ERC=$?
  EERR="$(cat "$W/ev.err")"
  M="$STORY/scanner-evidence/$1/evidence-manifest.json"
  [ -f "$M" ] || oops "no manifest: $EERR"
}

# _packet <run id>: the scanner part of the review packet, in PTEXT.
_packet() {
  : > "$W/packet.md"
  bash -c '. "$1"; _rpb_build_scanner_sections "$2" "$3" "$4"' _ \
    "$SCRIPTS_DIR/review-packet-builder.sh" "$STORY" "$1" "$W/packet.md" > "$W/packet.log" 2>&1 || oops "packet: $(cat "$W/packet.log")"
  PTEXT="$(cat "$W/packet.md")"
}

# _packages <format> <file>: the lines of the library with spaces for tabs.
_packages() { bash -c '. "$1"; lock_file_packages "$2" "$3"' _ "$LIB" "$1" "$2" | tr '\t' ' '; }

# --- One project for each form of a file ---

_pnpm_9() {
  _file pnpm-lock.yaml 'tool 11.0.0' <<'X'
---
lockfileVersion: '9.0'

importers:

  .:
    packageManagerDependencies:
      tool:
        specifier: 11.0.0
        version: 11.0.0

packages:

  tool@11.0.0:
    resolution: {integrity: sha512-a}

snapshots:

  tool@11.0.0: {}

---
lockfileVersion: '9.0'

packages:

  '@scope/one@1.0.0-rc.1':
    resolution: {integrity: sha512-b}

  weak@4.17.15:
    resolution: {integrity: sha512-c}
    engines: {node: '>=10'}

snapshots:

  other@1.0.0: {}
X
}

_pnpm_6() {
  _file pnpm-lock.yaml 'plain 1.0.0' <<'X'
lockfileVersion: '6.0'

packages:

  /plain@1.0.0:
    resolution: {integrity: sha512-a}
    dev: false

  /weak@4.17.15(peer@1.0.0)(@scope/peer@2.0.0):
    resolution: {integrity: sha512-b}
    peerDependencies:
      version: 9.9.9
    dev: false

  ? /@scope/long@1.0.1-beta.2(peer@1.0.0)
  : resolution: {integrity: sha512-c}
    dev: true
X
}

_pipfile() {
  _file Pipfile.lock "$(printf 'First.Name 1.0\ndev 1.1')" <<'X'
{"_meta": {"pipfile-spec": 6},
 "default": {"first-name": {"version": "==1.0"}},
 "develop": {"dev": {"version": "==1.1"}},
 "docs": {"weak": {"version": "==4.17.15"}},
 "more": {"weak": {"version": "==5.0"}}}
X
}

_yarn() {
  _file yarn.lock "$(printf ': 4.17.15\nreal 1.0.0')" <<'X'
__metadata:
  version: 8

"alias@npm:real@^1.0.0":
  version: 1.0.0
  resolution: "real@npm:1.0.0"
  linkType: hard

"here@workspace:.":
  version: 0.0.0-use.local
  resolution: "here@workspace:."
  linkType: soft

? "weak@npm:^4.0.0, weak@npm:^4.1.0"
:
  version: 4.17.15
  resolution: "weak@npm:4.17.15"
  linkType: hard
X
}

_mix() {
  _file mix.lock "$(printf 'plain 1.0.0\nalias 4.17.15')" <<'X'
%{
  "alias": {:hex, :weak, "4.17.15", "a", [:mix], [], "hexpm", "b"},
  "plain": {:hex, :plain, "1.0.0", "a", [:mix], [{:dep, "~> 1.0", [hex: :dep, repo: "hexpm", optional: false]}], "hexpm", "b"},
}
X
}

_renv() {
  _file renv.lock 'plain 1.0.0' <<'X'
{"R": {"Version": "4.3.0"}, "Packages": {
 "plain": {"Package": "plain", "Version": "1.0.0", "Source": "Repository", "Repository": "CRAN"},
 "copy": {"Package": "copy", "Version": "1.0.1", "Source": "Repository", "Repository": "RSPM"},
 "weak": {"Package": "weak", "Version": "4.17.15", "Source": "Repository", "Repository": "https://packagemanager.posit.co/cran/latest"}}}
X
}

_forms="_pnpm_9 _pnpm_6 _pipfile _yarn _mix _renv"

# --- The adapter ---

@test "lock file packages: what the report lacks is scanned once more, for each kind of file" {
  local form mode name
  for form in $_forms; do
    for mode in native container; do
      _again; "$form"; echo weak > "$ST/bad"
      name="$(cat "$LIST")"
      _adapter "$mode"
      same "$ARC" 0 "$form, $mode: exit code: $AERR"
      has " $(_found) " " weak " "$form, $mode: finding"
      same "$(_scan lockfiles_scanned)" "$name" "$form, $mode: scanned"
      same "$(_scan lockfiles_incomplete)" "" "$form, $mode: nothing is missing"
      has "$(_scan lockfiles_scanned_twice)" "$name (" "$form, $mode: named"
      same "$(_rest_calls)" 1 "$form, $mode: one more scan"
      # Everything in the report stands under the lock file of the project.
      same "$(printf '%s' "$FRAG" | jq -r '.raw | fromjson | [.results[].source.path | split("/") | last] | unique | join(" ")')" \
        "$name" "$form, $mode: paths in the report"
      lacks "$(printf '%s' "$FRAG" | jq -r .raw)" "osv-scan-" "$form, $mode: no temporary path"
    done
  done
}

@test "lock file packages: the number of packages that were scanned once more is right" {
  _pnpm_9; _adapter
  same "$(_scan lockfiles_scanned_twice)" "pnpm-lock.yaml (2)" "pnpm"
  has "$(cat "$ST/rest-calls")" "--lockfile package-lock.json:" "form of the list"
  _again; _pipfile; _adapter
  same "$(_scan lockfiles_scanned_twice)" "Pipfile.lock (2)" "two versions of one package"
  # The project itself is no package to look up.
  _again; _yarn; _adapter
  same "$(_scan lockfiles_scanned_twice)" "yarn.lock (1)" "own package"
  _again
  _file pnpm-lock.yaml 'plain 1.0.0' <<'X'
lockfileVersion: '6.0'

packages:

  /plain@1.0.0:
    dev: false

  /weak@1.0.0(plain@1.0.0):
    dev: false

  /weak@2.0.0(plain@1.0.0):
    dev: false
X
  _adapter
  same "$(_scan lockfiles_scanned_twice)" "pnpm-lock.yaml (2)" "two versions of one package, npm"
  same "$(_scan lockfiles_incomplete)" "" "both versions are in the report"
}

@test "lock file packages: a finding reaches manifest and register under the lock file" {
  mkdir -p "$REPO/app"
  _pnpm_9; echo weak > "$ST/bad"
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  same "$(jq -r '.complete' "$M")" true "complete"
  same "$(jq -r '.adapters[0].scan.lockfiles_scanned_twice[0]' "$M")" "pnpm-lock.yaml (2)" "manifest"
  has "$(cat "$STORY"/*.yaml "$STORY"/*/*.yaml 2>/dev/null)" "ID-weak" "register"
  _packet r1
  has "$PTEXT" "packages looked up from a list of their own: pnpm-lock.yaml (2)" "packet"
}

@test "lock file packages: without call analysis the second scan runs the same way" {
  _pnpm_9; echo weak > "$ST/bad"; : > "$ST/crash"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_found)" weak "finding"
  has "$(cat "$ST/rest-calls")" "--no-call-analysis=all" "option"
}

@test "lock file packages: a file of which the scanner reads nothing at all" {
  local mode
  for mode in native container; do
    _again; _pnpm_9; rm "$ST/read/pnpm-lock.yaml"; echo weak > "$ST/bad"
    _adapter "$mode"
    same "$ARC" 0 "$mode: exit code: $AERR"
    same "$(_found)" weak "$mode: finding"
    same "$(_scan lockfiles_without_packages)" "" "$mode: not called empty"
    same "$(printf '%s' "$FRAG" | jq -r 'has("raw")')" true "$mode: report"
  done
  # A file that really holds nothing stays empty.
  _again; printf "lockfileVersion: '9.0'\n\nimporters:\n\n  .: {}\n" | _file pnpm-lock.yaml
  _adapter
  same "$ARC" 0 "empty: exit code: $AERR"
  same "$(_scan lockfiles_without_packages)" pnpm-lock.yaml "empty: named"
  same "$(_rest_calls)" 0 "empty: no second scan"
}

@test "lock file packages: several files in folders, one scan for all of them" {
  _pnpm_9
  printf '{"_meta":{},"docs":{"weak":{"version":"==2.0"}}}' | _file "a b/Pipfile.lock"
  printf '{"lockfileVersion":3,"packages":{"node_modules/x":{"version":"1.0.0"}}}' | _file good/package-lock.json 'x 1.0.0'
  echo weak > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_found)" "weak weak" "findings"
  same "$(_rest_calls)" 1 "one scan"
  same "$(_scan lockfiles_scanned)" "a b/Pipfile.lock|good/package-lock.json|pnpm-lock.yaml" "scanned"
  same "$(_scan lockfiles_scanned_twice)" "a b/Pipfile.lock (1)|pnpm-lock.yaml (2)" "named"
}

@test "lock file packages: a package that is in neither report stops the run and is named" {
  _file renv.lock <<'X'
{"Packages": {
 "a": {"Package": "a", "Version": "1", "Source": "Bioconductor"},
 "b": {"Package": "b", "Version": "2", "Source": "Repository", "Repository": "https://r.example.com"},
 "c": {"Package": "c\u001b[31m`x", "Version": "3", "Source": "Repository", "Repository": "INTERN"},
 "d": {"Package": "d", "Version": "4", "Source": "Repository", "Repository": "INTERN"},
 "e": {"Package": "e", "Version": "5", "Source": "Repository", "Repository": "CRAN"}}}
X
  echo 'e 5' > "$ST/read/renv.lock"
  _collect r1
  same "$ERC" 2 "exit code"
  has "$EERR" "renv.lock: 4 of 5 packages are not in the report: a 1 Bioconductor, b 2 https://r.example.com, c?" "message"
  has "$EERR" ", ..." "more than three"
  lacks "$EERR" "$(printf '\033')" "control character"
  lacks "$EERR" '`' "mark of a code block"
  has "$EERR" "remediation: renv.lock: osv-scanner did not look up all packages" "remedy"
  lacks "$EERR" "install osv-scanner" "wrong advice"
  same "$(jq -r '.adapters[0].scan.lockfiles_scanned | length' "$M")" 0 "not called scanned"
  [ "$(_rest_calls)" -eq 0 ] || oops "names from another repository were sent: $(cat "$ST/rest-calls")"
  SOUT="$(bash "$STATUS_CMD" --story "$KEY")"
  same "$(printf '%s' "$SOUT" | cut -f2)" "failed scan" "status"
}

@test "lock file packages: the exit code that is shown is the one of the scan that left a report" {
  _renv; rm "$ST/read/renv.lock"
  jq -c '.Packages.other = {Package: "other", Version: "1", Source: "Bioconductor"}' "$REPO/renv.lock" > "$W/r" && cp "$W/r" "$REPO/renv.lock"
  _adapter
  [ "$ARC" -ne 0 ] || oops "exit code is 0"
  has "$AERR" "osv-scanner: exit 0, lock files not scanned: renv.lock; renv.lock: 1 of 4 packages" "message"
}

@test "lock file packages: findings of a complete file do not hide a missing package" {
  printf 'packages:\n  one:\n    source: hosted\n    version: "1.0.0"\n---\npackages:\n  two:\n    source: hosted\n    version: "2.0.0"\n' \
    | _file pubspec.lock 'one 1.0.0'
  echo one > "$ST/bad"
  _adapter
  [ "$ARC" -ne 0 ] || oops "exit code is 0"
  has "$AERR" "pubspec.lock: 1 of 2 packages are not in the report: two 2.0.0" "message"
}

@test "lock file packages: an entry with another layout is never left out" {
  local text
  while IFS= read -r text; do
    _again; printf '%b' "$text" | _file pnpm-lock.yaml 'x 1.0.0'
    _adapter
    [ "$ARC" -ne 0 ] || oops "accepted: $text"
    has "$AERR" "not in the report" "$text"
  done <<'X'
lockfileVersion: '9.0'\npackages: {a@1.0.0: {resolution: {integrity: x}}}\n
{"lockfileVersion": "9.0", "packages": {"a@1.0.0": {}}}\n
packages:\n  x@1.0.0:\n    resolution: {integrity: x}\n
lockfileVersion: '9.0'\npackages:\n  x@1.0.0:\n    dev: true\n - a@1.0.0\n
packages:\n  /x/1.0.0:\n    resolution: {integrity: x}\n
lockfileVersion: '9.0'\npackages:\n  x@1.0.0:\n    dev: true\n---\npackages:\n  x@1.0.0:\n    dev: true\n
X
  # A file that is not readable as JSON, though the scanner named it.
  _again; printf '{"packages": ' | _file composer.lock 'x 1.0.0'
  _adapter
  [ "$ARC" -ne 0 ] || oops "accepted: cut JSON"
  has "$AERR" "the file cannot be read" "cut JSON"
}

@test "lock file packages: a second scan that fails makes the run incomplete" {
  local what
  for what in crash empty; do
    _again; _pnpm_9; echo "$what" > "$ST/rest"
    _adapter
    [ "$ARC" -ne 0 ] || oops "$what: exit code is 0"
    same "$(printf '%s' "$FRAG" | jq -r .status)" errored "$what: status"
    has "$AERR" "pnpm-lock.yaml: 2 of 3 packages are not in the report: @scope/one 1.0.0-rc.1, weak 4.17.15" "$what: message"
    [ "$what" != crash ] || has "$AERR" "scanned once more: exit 2, no valid report (missing or empty): boom" "$what: reason"
    # The same when the first scan found nothing and left no report.
    rm "$ST/read/pnpm-lock.yaml"
    _adapter
    [ "$ARC" -ne 0 ] || oops "$what, no first report: exit code is 0"
  done
}

@test "lock file packages: a second scan has the time that is left" {
  _pnpm_9; echo slow > "$ST/rest"
  local began="$SECONDS"
  if command -v timeout >/dev/null || command -v gtimeout >/dev/null; then
    _adapter native --timeout 5
    [ "$((SECONDS - began))" -lt 15 ] || oops "the scan was not ended"
    [ "$ARC" -ne 0 ] || oops "exit code is 0"
    has "$AERR" "(the time limit of 5s was reached)" "reason"
  fi
  # No time is left at all: no scan is started.
  rm -f "$ST/rest-calls"
  _adapter native --timeout 0
  [ "$ARC" -ne 0 ] || oops "no time: exit code is 0"
  same "$(_rest_calls)" 0 "no time: no scan"
  has "$AERR" "(the time limit of 0s was reached)" "no time: reason"
}

@test "lock file packages: a filter file of the project counts for the second scan" {
  printf 'x\n' > "$REPO/keep"
  mkdir -p "$REPO/app"
  printf '{"_meta":{},"default":{"a":{"version":"==1"}},"docs":{"weak":{"version":"==2"}}}' | _file app/Pipfile.lock 'a 1'
  printf 'weak\n' > "$ST/bad"; cp "$ST/bad" "$ST/ignored"
  _adapter
  same "$(_found)" weak "without the filter file"
  printf '[[IgnoredVulns]]\nid = "ID-weak"\n' > "$REPO/app/osv-scanner.toml"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_found)" "" "with the filter file"
  same "$(printf '%s' "$SCAN" | jq -c .filtered)" '{"count":1,"by":"app/osv-scanner.toml"}' "named"
}

@test "lock file packages: files that are not counted are named and stop nothing" {
  printf 'a==1.0\n-r more.txt\n' | _file requirements.txt 'a 1.0'
  printf '<project/>\n' | _file java/pom.xml 'g:b 2.0'
  printf '{"_meta":{},"default":{"c":{"version":"==1"},"own":{"git":"https://example.com/own.git"},"near":{"path":"."}}}' | _file py/Pipfile.lock 'c 1'
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  same "$(_rest_calls)" 0 "no second scan"
  _packet r1
  SOUT="$(bash "$STATUS_CMD" --story "$KEY")"
  local text
  for text in "$PTEXT" "$SOUT"; do
    has "$text" "packages not counted: java/pom.xml, requirements.txt" "not counted"
    has "$text" "packages without a published version, not looked up: py/Pipfile.lock: own, near" "no version"
  done
  same "$(printf '%s' "$SOUT" | cut -f2)" scanned "status"
}

@test "lock file packages: a lock file further down is counted too, and stops nothing" {
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file Pipfile.lock 'a 1'
  mkdir -p "$REPO/samples"
  printf 'g:a:1=x\nnonsense\n' > "$REPO/samples/gradle.lockfile"; echo 'g:a 1' > "$ST/read/samples%gradle.lockfile"
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  same "$(jq -r '.adapters[0].scan.lockfiles_scanned | join(" ")' "$M")" Pipfile.lock "scanned"
  _packet r1
  has "$PTEXT" "packages missing in the report: samples/gradle.lockfile: 1 of 2 packages are not in the report: nonsense" "named"
}

@test "lock file packages: evidence of an older version is collected anew and shown" {
  _pnpm_9
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  local before; before="$(wc -l < "$ST/calls")"
  _evidence_again() { bash "$EVIDENCE" --story "$KEY" --run-id r1 --repo "$REPO" --file-list "$LIST" > /dev/null 2>&1; }
  _evidence_again
  same "$(wc -l < "$ST/calls")" "$before" "complete evidence is used again"
  lacks "$(bash "$STATUS_CMD")" "not counted" "new evidence"
  jq -c '.adapters[0].scan |= del(.lockfiles_not_counted, .lockfiles_scanned_twice, .lockfiles_incomplete, .packages_without_version)' \
    "$M" > "$W/old.json"
  cp "$W/old.json" "$M"
  has "$(bash "$STATUS_CMD")" "packages of the lock files not counted (evidence of an older version)" "older evidence"
  _evidence_again
  [ "$(wc -l < "$ST/calls")" -gt "$before" ] || oops "older evidence was used again"
}

@test "lock file packages: complete files are scanned once, with the same arguments" {
  _file package-lock.json "$(printf 'real 1.0.0\n@s/b 1.0.1\nc 2.0.0')" <<'X'
{"lockfileVersion": 3, "packages": {"": {"name": "p"}, "packages/w": {"name": "w", "version": "0.0.1"},
 "node_modules/w": {"resolved": "packages/w", "link": true}, "node_modules/alias": {"name": "real", "version": "1.0.0"},
 "packages/w/node_modules/@s/b": {"version": "1.0.1"}, "node_modules/c": {"version": "2.0.0"}}}
X
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(cat "$ST/calls")" "scan --format json --experimental-all-packages --recursive -- ." "arguments"
  same "$(_rest_calls)" 0 "no second scan"
  same "$(_scan lockfiles_scanned_twice)$(_scan lockfiles_incomplete)$(_scan lockfiles_not_counted)" "" "nothing to name"
  rm "$ST/calls"; _adapter container
  same "$(cat "$ST/calls")" "scan --format json --experimental-all-packages --recursive -- /workspace" "arguments, container"
}

# --- The library ---

# _holds <format> <expected lines>: content from stdin.
_holds() {
  cat > "$W/lock"
  same "$(_packages "$1" "$W/lock")" "$2" "$1"
}

@test "lock file packages: the packages of each kind of file" {
  [ -f "$LIB" ] || oops "library is missing"
  _holds package-lock.json "$(printf 'P a 1.0.0\nP b 1.0.1\nP real 2.0.0\nL dir\nL git')" <<< \
    '{"dependencies":{"a":{"version":"1.0.0","dependencies":{"b":{"version":"1.0.1"}}},"x":{"version":"npm:real@2.0.0"},"dir":{"version":"file:../d"},"git":{"version":"git+https://e.com/a.git#1"}}}'
  _holds package-lock.json "$(printf 'P one 1\nP two 2')" <<< \
    '{"packages":{"node_modules/one":{"version":"1"},"node_modules/own":{"resolved":"own","link":true}}} {"packages":{"node_modules/two":{"version":"2"}}}'
  _holds package-lock.json "P a 1.0.0" <<< '{"packages":{},"dependencies":{"a":{"version":"1.0.0"}}}'
  _holds composer.lock "$(printf 'P v/a 1.0\nP v/b v2.0')" <<< \
    '{"packages":[{"name":"v/a","version":"1.0"}],"packages-dev":[{"name":"v/b","version":"v2.0"}]}'
  _holds packages.lock.json "$(printf 'P A 1.0\nP B 2.0')" <<< \
    '{"version":1,"dependencies":{"net6.0":{"A":{"type":"Direct","resolved":"1.0"},"own":{"type":"Project"}},"net8.0":{"B":{"type":"Transitive","resolved":"2.0"}}}}'
  _holds conan.lock "$(printf 'P a 1.0\nP b 2.0\nP c 3.0\nL d')" <<< \
    '{"version":"0.5","requires":["a/1.0#r%1"],"build_requires":["b/2.0@u/c#r"],"python_requires":["c/3.0"],"config_requires":["d/4.0"]}'
  _holds conan.lock "P a 1.0" <<< '{"graph_lock":{"nodes":{"0":{"requires":["1"]},"1":{"ref":"a/1.0#r"}}}}'
  _holds renv.lock "$(printf 'P a 1.0 CRAN\nL b')" <<< \
    '{"Packages":{"a":{"Package":"a","Version":"1.0","Source":"Repository","Repository":"CRAN"},"b":{"Package":"b","Version":"2","Source":"GitHub"}}}'
  _holds yarn.lock "$(printf 'P @s/a 1.0.1\nP b 1.0.0\nP real 2.0.0\nP @s/long 3.1.0')" <<'X'
# yarn lockfile v1


"@s/a@^1.0.0", "@s/a@^1.0.1":
  version "1.0.1"
  dependencies:
    version "9.9"

b@1.0.0, b@^1:
  version "1.0.0"

"x@npm:real@^2.0.0":
  version "2.0.0"

? "@s/long@npm:^3.0.0, @s/long@npm:^3.1.0"
:
  version: 3.1.0
X
  _holds pnpm-lock.yaml "$(printf 'P a 1.0.0\nP @s/b 1.0.1\nP c 1.0.2\nP git 3.0.0')" <<'X'
lockfileVersion: 5.4

packages:

  /a/1.0.0_peer@1.0.0:
    resolution: {integrity: x}

  /@s/b/1.0.1_@s+p@1.0.0:
    resolution: {integrity: x}

  registry.example.com/c/1.0.2:
    resolution: {integrity: x}

  github.com/u/git/0123abcd:
    resolution: {tarball: x}
    name: git
    version: 3.0.0
X
  _holds pnpm-lock.yaml "$(printf 'P reg 1.0.0\nL near\nP git 1.0.4\nP @s/a 1.0.0+build')" <<'X'
lockfileVersion: '6.1'
packages:
    registry.example.com/reg@1.0.0:
        resolution:
            version: 9.9.9
    near@file:../near:
        resolution: {directory: ../near, type: directory}
    git@https://codeload.example.com/git@v1/0123abcd:
        version: 1.0.4
    "@s/a@1.0.0+build":
        dev: true
overrides:
  z@1.0.0: 2.0.0
X
  _holds poetry.lock "$(printf 'P a 1.0\nP b 2.0\nL c')" <<'X'
[[package]]
name = "a"
version = "1.0" # comment

[package.dependencies]
version = "9"

[[package]]
version = "2.0"
name = 'b'

[[package]]
name = "c"

[metadata]
name = "z"
version = "9"
X
  _holds Gemfile.lock "$(printf 'P a 1.0\nP nat 2.0\nP second 3.0')" <<'X'
GEM
  remote: https://rubygems.org/
  specs:
    a (1.0)
      dep (~> 1)
    nat (2.0-x86_64-linux)

GEM
  specs:
    second (3.0)

DEPENDENCIES
  a (= 1.0)
X
  _holds gradle.lockfile "$(printf 'P g:a 1.0\nU broken')" <<< "$(printf '# comment\ng:a:1.0=x,y\r\nbroken\nempty=')"
  _holds mix.lock "$(printf 'P a 1.0.0\nP b-c 2.0.0')" <<< \
    '%{"x": {:hex, :a, "1.0.0", "s", [:mix], [{:d, "~> 1", [hex: :d]}], "hexpm"}, "y": {:hex, :"b-c", "2.0.0"}, "g": {:git, "https://e.com/g.git", "01", []}}'
  _holds pubspec.lock "$(printf 'P a 1.0.0\nL g')" <<'X'
packages:
  a:
    description:
      name: a
      version: "9"
    source: hosted
    version: "1.0.0"
  flutter:
    source: sdk
    version: "0.0.0"
  g:
    source: git
    version: "2.0.0"
sdks:
  dart: ">=3.0.0"
X
  _holds go.mod "$(printf 'P e.com/one v1.0.0\nP e.com/two v2.0.0+incompatible\nP e.com/fork v9.0.0\nP e.com/pin2 v8.0.0\nL e.com/near')" <<'X'
module e.com/m
go 1.22
require e.com/one v1.0.0 // indirect
require (
	e.com/two v2.0.0+incompatible
	// e.com/no v1.0.0
	e.com/old v1.0.0
	e.com/pin v1.1.0
	e.com/near v1.0.0
)
exclude e.com/two v1.0.0
replace e.com/old => e.com/fork v9.0.0
replace (
	e.com/pin v1.1.0 => e.com/pin2 v8.0.0
	e.com/near => ../near
)
X
}

@test "lock file packages: a file that cannot be read or is not counted is told apart" {
  run -1 bash -c '. "$1"; lock_file_packages package-lock.json "$2"' _ "$LIB" "$W/nothing"
  printf 'x\n' > "$W/lock"
  run -2 bash -c '. "$1"; lock_file_packages requirements.txt "$2"' _ "$LIB" "$W/lock"
  run -2 bash -c '. "$1"; lock_file_packages uv.lock "$2"' _ "$LIB" "$W/lock"
  run ! bash -c '. "$1"; lock_file_packages package-lock.json "$2"' _ "$LIB" "$W/lock"
}

@test "lock file packages: names are compared as the ecosystem does, versions exactly" {
  printf 'P\tMy_Pkg.x\t1.0\nP\ta\tv2\nP\tb\t1.0\nU\todd\n' > "$W/have"
  printf 'my-pkg-x\t1.0\na\t2\nb\t1.0.1\n' > "$W/shown"
  _missing() { bash -c '. "$1"; lock_file_missing "$2" "$3" "$4"' _ "$LIB" "$1" "$W/have" "$W/shown" | tr '\t\n' ' ;'; }
  same "$(_missing poetry.lock)" "P b 1.0;U odd;" "Python"
  same "$(_missing package-lock.json)" "P My_Pkg.x 1.0;P b 1.0;U odd;" "npm"
  : > "$W/shown"
  same "$(_missing poetry.lock)" "P My_Pkg.x 1.0;P a v2;P b 1.0;U odd;" "empty report"
}

@test "lock file packages: odd characters in a name never reach the second list" {
  printf 'P\tgood\t1.0\nP\tbad"] x\t1.0\nP\tworse\t1.0", "y\n' > "$W/missing"
  local format
  for format in pnpm-lock.yaml Pipfile.lock; do
    mkdir -p "$W/out"
    bash -c '. "$1"; lock_file_supplement "$2" "$3" "$4"' _ "$LIB" "$format" "$W/missing" "$W/out" > "$W/line"
    same "$(grep -c good "$(cut -d' ' -f2- "$W/line")")" "$(grep -cE 'good|bad|worse' "$(cut -d' ' -f2- "$W/line")")" "$format"
    rm -rf "${W:?}/out"
  done
}

@test "lock file packages: page, skill text and changelog say what is compared and what is not" {
  local root skill page text note n=0
  root="$SCRIPTS_DIR/../../.."
  skill="$(cat "$SCRIPTS_DIR/../skills/gaia-review-security/SKILL.md")"
  page="$(sed 's/<[^>]*>//g' "$root/documentation/commands/gaia-review-security.html")"
  # Each note that the scripts can print about packages is explained to the reviewer.
  while IFS= read -r note; do
    n=$((n + 1))
    has "$skill" "\`$note" "skill text: note"
  done < <(sed -n 's/^ *"\(packages [^"]*[a-z)]\)[: ]*".*/\1/p' "$SCRIPTS_DIR/lib/scanner-report-check.sh")
  same "$n" 5 "number of notes"
  for text in "$skill" "$page"; do
    has "$text" "packages of each lock file are counted and compared with" "the comparison"
    has "$text" "packages of the lock files not counted" "older reviews"
  done
  has "$page" "The packages of a requirements.txt and a pom.xml are not counted" "page: files that are not counted"
  has "$page" "the review stops and names the file" "page: packages that stay missing"
  has "$page" "scanner-evidence-status.sh" "page: how to find older reviews"
  text="$(cat "$SCRIPTS_DIR/../CHANGELOG.md")"
  has "$text" "counts the packages of every lock file" "changelog: the comparison"
  has "$text" '`requirements.txt` and `pom.xml` are not counted' "changelog: files that are not counted"
  has "$text" "which passed security reviews have such evidence" "changelog: older reviews"
}
