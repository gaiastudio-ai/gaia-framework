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
  printf -v KEY 'E%d-S%d' 999 1
  STORY="$W/.gaia/artifacts/implementation-artifacts/epic-test/$KEY-a-story"
  mkdir -p "$ST/read" "$W/bin" "$REPO" "$W/.gaia/config" "$STORY"
  printf -- '---\nkey: "%s"\nstatus: review\n---\n# Story\n\n| Review | Status |\n|---|---|\n| Security Review | PASSED |\n' \
    "$KEY" > "$STORY/story.md"
  export PROJECT_ROOT="$W" CLAUDE_PROJECT_ROOT="$W" PROJECT_PATH="$W" GAIA_NO_PROJECT_WALKUP=1
  export PROJECT_CONFIG="$W/.gaia/config/project-config.yaml"
  printf 'project_name: t\ntools:\n  deps:\n    provider: osv-scanner\n' > "$PROJECT_CONFIG"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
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
#   rest                 what a scan of other files does: crash, empty, slow or late
#   git                  the report names the repository too, as a source of its own
#   local                a scan of one project file finds only own packages: exit 0
#   version              the version it says it has (default: 1.7.4)
#   passed-over          a path that a scan of a folder leaves out
#   err, rest-err        what a scan of the project, or of other files, writes as
#                        error output
#   calls, rest-calls    the arguments of each scan
# A third word behind a version makes it a package of the project itself. In a
# name %20 is a blank; % alone is an empty name, - an empty version.
# Like the real tools it refuses an option of the other version, and only 1.x
# reads a link in a folder.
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
[ "$*" != --version ] || { echo "osv-scanner version: $(cat "$S/version" 2>/dev/null || echo 1.7.4)"; exit 0; }
version="$(cat "$S/version" 2>/dev/null || echo 1.7.4)"
for a in "$@"; do
  case "${version%%.*}$a" in
    1--|2--) break ;;
    2--experimental-all-packages|1--all-packages|1--no-resolve)
      echo "flag provided but not defined: ${a#-}" >&2; exit 127 ;;
  esac
done
links=(-name .git); [ "${version%%.*}" = 2 ] || links=(-type l)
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
        composer.lock) jq -r '.packages[] | "\(.name) \(.version)"' "$real" ;;
        package-lock.json) jq -r '.packages[] | "\(.name) \(.version)"' "$real" ;;
        renv.lock) jq -r '.Packages[] | select(.Repository == "CRAN") | "\(.Package) \(.Version)"' "$real" ;;
        poetry.lock|Cargo.lock) sed -n -e 's/^name = "\(.*\)"$/\1/p' -e 's/^version = "\(.*\)"$/\1/p' "$real" | paste -d ' ' - - ;;
        mix.lock) sed -n 's/^  "\([^"]*\)": {:hex, :[^,]*, "\([^"]*\)".*/\1 \2/p' "$real" ;;
      esac ;;
  esac
}
project=false; files=(); last=""; dirs=false; calls=default
for a in "$@"; do
  if [ "$dirs" = true ]; then
    while IFS= read -r f; do
      [ -f "$f" ] && [ "${f#"$REPO"/}" != "$(cat "$S/passed-over" 2>/dev/null)" ] || continue
      files+=("${f##*/} ${a%/}/${f#"$(_real "$a")"/}")
    done < <(find "$(_real "$a")" -name .git -prune -o \( -type f -o "${links[@]}" \) -print | sort)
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
  cat "$S/rest-err" >&2 2>/dev/null || true
  case "$(cat "$S/rest" 2>/dev/null)" in
    crash) echo 'boom' >&2; exit 2 ;;
    empty) printf '{"results":[]}\n'; exit 0 ;;
    slow) exec /bin/sleep 20 3>&- ;;
    late) /bin/sleep 7 3>&-; printf '{"results":[]}\n'; exit 0 ;;
  esac
else
  printf '%s\n' "$*" >> "$S/calls"
  cat "$S/err" >&2 2>/dev/null || true
  if [ -f "$S/crash" ] && [ "$calls" = default ]; then echo 'internal error' >&2; exit 1; fi
fi
out="$S/out.$$"; : > "$out"
for f in "${files[@]}"; do
  path="${f#* }"; shown="$path"
  case "$path" in /*) ;; *) shown="$PWD/${path#./}" ;; esac
  n=0
  while read -r name version own; do
    [ -n "$name" ] || continue
    n=$((n + 1)); bad=false; name="${name//%20/ }"; [ "$name" != % ] || name=""; [ "$version" != - ] || version=""
    if grep -qxF -- "$name" "$S/bad" 2>/dev/null; then
      bad=true
      if [ -f "$(dirname "$(_real "$path")")/osv-scanner.toml" ] && grep -qxF -- "$name" "$S/ignored" 2>/dev/null; then
        bad=false
        echo "Loaded filter from: $(dirname "$shown")/osv-scanner.toml" >&2
        echo 'Filtered 1 vulnerability from output' >&2
      fi
    fi
    jq -nc --arg p "$shown" --arg n "$name" --arg v "$version" --arg own "$own" --argjson bad "$bad" \
      '{p: $p, e: ({package: ({name: $n, version: $v, ecosystem: "x"} + (if $own == "" then {} else {purl: "pkg:npm/\($n)?source=LOCAL"} end))} + (if $bad then {vulnerabilities: [{id: ("ID-" + $n), summary: "bad", database_specific: {severity: "HIGH"}}]} else {} end))}' >> "$out"
  done < <(_packages "$path" "${f%% *}")
  [ "$n" = 0 ] || printf 'Scanned %s file and found %s packages\n' "$shown" "$n" >&2
done
if [ -f "$S/local" ] && [ "$project" = false ] && [ ! -s "$out" ]; then printf '{"results":[]}\n'; rm -f "$out"; exit 0; fi
if [ -f "$S/git" ] && [ "$project" = true ]; then
  jq -nc --arg p "$PWD/" '{p: $p, t: "git", e: {package: {name: "", version: "", ecosystem: "", commit: "0123"}}}' >> "$out"
fi
if [ ! -s "$out" ]; then echo 'No package sources found' >&2; rm -f "$out"; exit 128; fi
jq -sc '{results: (group_by(.p) | map({source: {path: .[0].p, type: (.[0].t // "lockfile")}, packages: map(.e)}))}' "$out"
rc=0; ! grep -q '"ID-' "$out" || rc=1
rm -f "$out"; exit "$rc"
SH
  } > "$W/bin/osv-scanner"
  chmod +x "$W/bin/osv-scanner"
  cp "$W/bin/osv-scanner" "$W/bin/docker"
  # macOS has no timeout command, so the tests bring their own. It leaves no
  # process behind.
  cat > "$W/bin/timeout" <<'SH'
#!/usr/bin/env bash
limit="$1"; shift
"$@" & child=$!
( nap=""; trap '[ -z "$nap" ] || kill "$nap"; exit 0' TERM
  /bin/sleep "$limit" & nap=$!
  wait "$nap"; kill "$child" ) > /dev/null 2>&1 3>&- & clock=$!
rc=0; wait "$child" || rc=$?
kill "$clock" 2>/dev/null; wait "$clock" 2>/dev/null
[ "$rc" -ne 143 ] || rc=124
exit "$rc"
SH
  chmod +x "$W/bin/timeout"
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

# As pnpm writes it with the format v13: its own packages in front.
_pnpm_13() {
  _file pnpm-lock.yaml 'tool 12.0.0' <<'X'
---
lockfileVersion: '9.0'

packages:

  tool@12.0.0:
    resolution: {integrity: sha512-a}

---
{
	"lockfileVersion": "13.0",

	"projects": {
		".": {
			"dependencies": {
				"weak": "^4.17.15",
			},
		},
	},

	"packages": {
		"@scope/one@1.0.0-rc.1": {
			"integrity": "sha512-b",
		},
		"weak@4.17.15": {
			"integrity": "sha512-c",
			"engines": {
				"node": ">=10",
			},
		},
	},
}
X
}

_forms="_pnpm_9 _pnpm_13 _pnpm_6 _pipfile _yarn _mix _renv"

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
  has "$(cat "$STORY"/*/*.yaml)" "finding ID-weak in pnpm-lock.yaml" "register"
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
  _adapter native --timeout 5
  [ "$((SECONDS - began))" -lt 15 ] || oops "the scan was not ended"
  [ "$ARC" -ne 0 ] || oops "exit code is 0"
  has "$AERR" "(the time limit of 5s was reached)" "reason"
  # No time is left at all: no scan is started.
  rm -f "$ST/rest-calls"
  _adapter native --timeout 0
  [ "$ARC" -ne 0 ] || oops "no time: exit code is 0"
  same "$(_rest_calls)" 0 "no time: no scan"
  has "$AERR" "(the time limit of 0s was reached)" "no time: reason"
}

@test "lock file packages: without a timeout command the clock ends a second scan" {
  _pnpm_9; echo late > "$ST/rest"
  # All commands but this one.
  local dir IFS=:
  mkdir "$W/all"
  for dir in $PATH; do find "$dir/" -maxdepth 1 ! -type d ! -name timeout ! -name gtimeout -exec sh -c 'for f; do [ -e "$0/${f##*/}" ] || ln -s "$f" "$0/"; done' "$W/all" {} + 2>/dev/null || true; done
  unset IFS
  local before="$PATH"
  PATH="$W/all"
  ! command -v timeout || oops "the command is still there"
  _adapter native --timeout 5
  PATH="$before"
  [ "$ARC" -ne 0 ] || oops "exit code is 0"
  has "$AERR" "(the time limit of 5s was reached)" "reason"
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
  printf '{"lockfileVersion":3,"packages":{"node_modules/d":{"version":"1.0.0"},"node_modules/peer":{"peer":true}}}' | _file web/package-lock.json 'd 1.0.0'
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  same "$(_rest_calls)" 0 "no second scan"
  _packet r1
  SOUT="$(bash "$STATUS_CMD" --story "$KEY")"
  local text
  for text in "$PTEXT" "$SOUT"; do
    has "$text" "packages not counted: java/pom.xml, requirements.txt" "not counted"
    has "$text" "packages from a folder, an address or a code repository, or without a version, not checked for certain: py/Pipfile.lock: own, near" "no registry"
    has "$text" "web/package-lock.json: peer (no version in the file)" "the reason"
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
  mv "$REPO/samples/gradle.lockfile" "$REPO/samples/buildscript-gradle.lockfile"
  mv "$ST/read/samples%gradle.lockfile" "$ST/read/samples%buildscript-gradle.lockfile"
  _adapter
  has "$(_scan lockfiles_incomplete)" "samples/buildscript-gradle.lockfile: 1 of 2 packages" "the other name of this kind"
}

@test "lock file packages: osv-scanner 2 and the count name a package once" {
  echo 2.8.1 > "$ST/version"
  printf '{"lockfileVersion":3,"packages":{"":{"dependencies":{"near":"file:near"}},"node_modules/d":{"version":"1.0.0"},"node_modules/peer":{"peer":true},"node_modules/quiet":{"peer":true},"node_modules/near":{"resolved":"near","link":true}}}' \
    | _file web/package-lock.json 'd 1.0.0
peer
near 0.0.0 own'
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  has "$(tail -n 1 "$ST/calls")" "--all-packages --no-resolve" "options of 2.x"
  same "$(jq -c '.adapters[0].scan | [.packages_not_looked_up, .packages_of_the_project, .packages_without_version]' "$M")" \
    '[["peer in web/package-lock.json (no fixed version)"],["near 0.0.0 in web/package-lock.json"],["web/package-lock.json: quiet (no version in the file)"]]' "each once"
  SOUT="$(bash "$STATUS_CMD" --story "$KEY")"
  same "$(printf '%s' "$SOUT" | cut -f2)" "scanned, 1 package not looked up" "status"
}

@test "lock file packages: a Composer name with a capital is looked up in small letters" {
  printf '{"packages":[{"name":"Acme/Tool","version":"v1.0.0"},{"name":"acme/other","version":"2.0.0"}],"packages-dev":[]}' \
    | _file composer.lock 'Acme/Tool v1.0.0
acme/other 2.0.0'
  printf 'acme/tool\n' > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "composer.lock (1)" "only the one with a capital"
  same "$(_found)" acme/tool "finding"
}

@test "lock file packages: a lock file further down that is a link is looked up or named" {
  local version twice named want text="a link to a file that is missing or outside the project, not read"
  _pnpm_9
  mkdir -p "$REPO/real" "$REPO/sub" "$REPO/out" "$REPO/gone" "$W/else"
  printf '{"lockfileVersion":3,"packages":{"node_modules/inner":{"version":"1.0.0"}}}' | tee "$REPO/real/list" > "$W/else/package-lock.json"
  ln -s ../real/list "$REPO/sub/package-lock.json"
  ln -s "$W/else/package-lock.json" "$REPO/out/package-lock.json"
  ln -s nowhere "$REPO/gone/package-lock.json"
  mkdir "$REPO/whole" "$REPO/round"
  ln -s "$(cd "$REPO" && pwd -P)/real/list" "$REPO/whole/package-lock.json"
  ln -s package-lock.json "$REPO/round/package-lock.json"
  printf 'inner\n' > "$ST/bad"
  # Only 1.x reads the file outside the project, and then that is not denied.
  echo 'inner 1.0.0' > "$ST/read/out%package-lock.json"
  for version in 2.8.1 1.7.4; do
    echo "$version" > "$ST/version"
    want="gone/package-lock.json: $text|out/package-lock.json: $text|round/package-lock.json: $text"
    [ "$version" = 2.8.1 ] || want="gone/package-lock.json: $text|round/package-lock.json: $text"
    _collect "r-$version"
    same "$ERC" 0 "$version: exit code: $EERR"
    twice="$(jq -r '.adapters[0].scan.lockfiles_scanned_twice | join(" ")' "$M")"
    has "$twice" "sub/package-lock.json (1) whole/package-lock.json (1)" "$version: looked up"
    lacks "$twice" "out/" "$version: a file outside is not looked up for the count"
    named="$(jq -r '.adapters[0].scan.lockfiles_incomplete | sort | join("|")' "$M")"
    same "$named" "$want" "$version: named"
    named="$(jq -r '[.findings[].lockfile] | sort | join(" ")' "$STORY/scanner-evidence/r-$version/osv-scanner.json")"
    want="out/package-lock.json sub/package-lock.json whole/package-lock.json"
    [ "$version" = 1.7.4 ] || want="sub/package-lock.json whole/package-lock.json"
    same "$named" "$want" "$version: findings"
  done
  # One that the story changed is a file of the list, and has its own message.
  printf 'out/package-lock.json\n' >> "$LIST"; echo 2.8.1 > "$ST/version"
  _adapter
  lacks "$(_scan lockfiles_incomplete)" "out/package-lock.json: $text" "a file of the list"
}

@test "lock file packages: what lies further down is found in the same way with git and without" {
  local way text="a link to a file that is missing or outside the project, not read" list='{"lockfileVersion":3,"packages":{"node_modules/inner":{"version":"1.0.0"}}}'
  for way in git none; do
    _again
    # The names of the folders mean something to git or to find.
    printf '{"lockfileVersion":3,"packages":{"node_modules/x":{"version":"1.0.0"}}}' | tee "$W/one" | _file "-v/package-lock.json" 'x 1.0.0'
    _file ":(y)/package-lock.json" 'x 1.0.0' < "$W/one"
    _file "!/package-lock.json" 'x 1.0.0' < "$W/one"
    mkdir -p "$REPO/-v/a b" "$REPO/!/gone" "$REPO/:(y)/$(printf 'x\ny')" "$REPO/:(y)/plain"
    printf '%s' "$list" | tee "$REPO/list" > "$REPO/:(y)/plain/package-lock.json"
    ln -s ../../list "$REPO/-v/a b/package-lock.json"
    ln -s nowhere "$REPO/!/gone/package-lock.json"
    ln -s ../../list "$REPO/:(y)/$(printf 'x\ny')/package-lock.json"
    echo inner > "$ST/bad"
    [ "$way" = git ] || rm -rf "${REPO:?}/.git"
    _adapter
    same "$ARC" 0 "$way: exit code: $AERR"
    same "$(_scan lockfiles_scanned_twice)" "-v/a b/package-lock.json (1)|:(y)/plain/package-lock.json (1)" "$way: looked up"
    same "$(_scan lockfiles_incomplete)" "!/gone/package-lock.json: $text" "$way: named"
    same "$(_scan lockfiles_not_counted)" ":(y)/x?y/package-lock.json" "$way: a name with a line break"
  done
}

@test "lock file packages: a lock file in a repository inside the repository is looked up" {
  local kind
  _pnpm_9
  for kind in new submodule broken; do
    rm -rf "${REPO:?}/in"; mkdir -p "$REPO/in/a" "$REPO/in/skip"
    git -C "$REPO/in" init -q
    printf '{"lockfileVersion":3,"packages":{"node_modules/inner":{"version":"1.0.0"}}}' | tee "$REPO/in/skip/package-lock.json" > "$REPO/in/a/package-lock.json"
    printf 'skip/\n' > "$REPO/in/.gitignore"
    if [ "$kind" != new ]; then
      git -C "$REPO/in" add -A
      git -C "$REPO/in" -c user.email=a@b -c user.name=a commit -qm x
      git -C "$REPO" add in 2> /dev/null
    fi
    if [ "$kind" = broken ]; then rm -rf "$REPO/in/.git" "$REPO/in/skip"; echo 'gitdir: /nowhere' > "$REPO/in/.git"; fi
    _adapter
    same "$ARC" 0 "$kind: exit code: $AERR"
    has "|$(_scan lockfiles_scanned_twice)|" "|in/a/package-lock.json (1)|" "$kind: looked up"
    lacks "$(_scan lockfiles_scanned_twice)" "in/skip" "$kind: a file that .gitignore names"
  done
}

@test "lock file packages: a linked lock file of the story is looked up, also with findings" {
  local kind version
  mkdir -p "$REPO/real" "$REPO/sub" "$W/else"
  printf '{"lockfileVersion":3,"packages":{"node_modules/inner":{"version":"1.0.0"}}}' | tee "$REPO/real/package-lock.json" > "$W/else/package-lock.json"
  echo inner > "$ST/bad"
  for kind in "file 2.8.1" "folder 2.8.1" "folder 1.7.4"; do
    version="${kind#* }"; kind="${kind% *}"; echo "$version" > "$ST/version"
    rm -rf "${REPO:?}/sub"; mkdir "$REPO/sub"
    if [ "$kind" = file ]; then ln -s ../real/package-lock.json "$REPO/sub/package-lock.json"; else ln -s ../real "$REPO/sub/dir"; fi
    if [ "$kind" = file ]; then echo sub/package-lock.json > "$LIST"; else echo sub/dir/package-lock.json > "$LIST"; fi
    echo 'inner 1.0.0' > "$ST/read/$(tr / % < "$LIST")"
    _adapter
    same "$ARC" 0 "$kind: exit code: $AERR"
    same "$(_scan lockfiles_scanned)" "$(cat "$LIST")" "$kind: scanned"
    same "$(printf '%s' "$FRAG" | jq -r --rawfile list "$LIST" '.findings[] | select(.lockfile + "\n" == $list) | .package')" inner "$kind: finding"
  done
  # A file without a link that is passed over has another cause.
  rm -rf "${REPO:?}/sub"; mkdir "$REPO/sub"; cp "$REPO/real/package-lock.json" "$REPO/sub/"
  echo sub/package-lock.json > "$LIST"; echo sub/package-lock.json > "$ST/passed-over"; echo 2.8.1 > "$ST/version"
  _adapter
  [ "$ARC" -ne 0 ] || oops "a file that was passed over counts as scanned"
  rm "$ST/passed-over"
  # One that leads out of the project has to be put there.
  rm -rf "${REPO:?}/sub"; mkdir "$REPO/sub"; ln -s "$W/else/package-lock.json" "$REPO/sub/package-lock.json"
  echo sub/package-lock.json > "$LIST"
  _adapter
  [ "$ARC" -ne 0 ] || oops "a link out of the project counts as scanned"
  has "$(_scan remedies)" "sub/package-lock.json: this file is a link" "named"
}

@test "lock file packages: a link to nowhere as the only lock file of a story is named and not clean" {
  local version name named
  for version in 1.7.4 2.8.1; do
    echo "$version" > "$ST/version"
    for name in package-lock.json app/uv.lock app/requirements-dev.txt; do
      rm -rf "${REPO:?}"/*; mkdir -p "$REPO/app/src"; echo x > "$REPO/app/src/a.js"
      echo app/src/a.js > "$LIST"
      ln -s nowhere "$REPO/$name"
      _collect "dead-$version-${name##*/}"
      same "$ERC" 2 "$version, $name: exit code of the evidence run"
      has "$EERR" "lock files not scanned: $name: a link that leads to no file" "$version, $name: reason"
      has "$EERR" "$name: this link leads to no file. Put the real lock file there" "$version, $name: way out"
      named="$(jq -r '[.complete, .adapters[0].state] + .adapters[0].scan.lockfiles_expected | join(" ")' "$M")"
      same "$named" "false ran_and_errored $name" "$version, $name: manifest"
    done
    # In a circle, to a folder, and the link itself as the changed file.
    rm -rf "${REPO:?}"/*; mkdir "$REPO/dir"
    ln -s yarn.lock "$REPO/yarn.lock"; ln -s dir "$REPO/go.mod"; echo yarn.lock > "$LIST"
    _adapter
    same "$ARC" 1 "$version: circle and folder: exit code"
    has "$AERR" "lock files not scanned: go.mod, yarn.lock: a link" "$version: circle and folder"
    # Another folder of the story has a lock file: named, as beside one.
    rm -rf "${REPO:?}"/*; mkdir "$REPO/a" "$REPO/web"; echo x > "$REPO/a/a.js"
    ln -s nowhere "$REPO/a/package-lock.json"
    printf '{"lockfileVersion":3,"packages":{"node_modules/inner":{"version":"1.0.0"}}}' > "$REPO/web/package-lock.json"
    # A link that leads to a file is not named, also of a file that is not read.
    echo x > "$REPO/web/list"; ln -s list "$REPO/web/bun.lock"
    echo 'inner 1.0.0' > "$ST/read/web%package-lock.json"
    printf 'a/a.js\nweb/package-lock.json\n' > "$LIST"
    _adapter
    same "$ARC" 0 "$version: another folder: exit code: $AERR"
    same "$(_scan lockfiles_incomplete)" "a/package-lock.json: a link to a file that is missing or outside the project, not read" "$version: another folder"
  done
}

@test "lock file packages: what osv-scanner 2 leaves out by itself is looked up again" {
  echo 2.8.1 > "$ST/version"
  _file Cargo.lock 'dep 1.0.0' <<'X'
version = 3

[[package]]
name = "own"
version = "0.1.0"

[[package]]
name = "dep"
version = "1.0.0"
source = "registry+https://github.com/rust-lang/crates.io-index"
X
  printf 'own\n' > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "Cargo.lock (1)" "second scan"
  same "$(_found)" own "finding of the second scan"
  # 2.x reads a crate only with a source, and an Elixir package only with a
  # checksum of 40 digits or more.
  . "$SCRIPTS_DIR/lib/lock-file-packages.sh"
  mkdir "$W/rest"; printf 'P\ta\t1.0.0\n' > "$W/one"
  lock_file_supplement Cargo.lock "$W/one" "$W/rest" > /dev/null
  has "$(cat "$W/rest/Cargo.lock")" 'source = "registry+https://github.com/rust-lang/crates.io-index"' "source"
  lock_file_supplement mix.lock "$W/one" "$W/rest" > /dev/null
  grep -qE '\{:hex, :a, "1\.0\.0", "0{64}", ' "$W/rest/mix.lock" || oops "no checksum: $(cat "$W/rest/mix.lock")"
}

@test "lock file packages: a package that a filter file took out is named and stops nothing" {
  echo 2.8.1 > "$ST/version"
  local filter='[[PackageOverrides]]'
  printf '{"lockfileVersion":3,"packages":{"node_modules/@s/a":{"version":"1.0.0"},"node_modules/b":{"version":"2.0.0"}}}' \
    | _file web/package-lock.json 'b 2.0.0'
  echo crash > "$ST/rest"
  echo 'Package npm/@s/a/1.0.0 has been filtered out because: known' > "$ST/err"
  # The message alone says nothing.
  _collect r1
  same "$ERC" 2 "no filter file: exit code"
  echo "$filter" > "$REPO/osv-scanner.toml"
  _collect r2
  same "$ERC" 2 "filter file of another folder: exit code"
  echo "$filter" > "$REPO/web/osv-scanner.toml"
  _collect r3
  same "$ERC" 0 "exit code: $EERR"
  same "$(jq -c '.adapters[0].scan.packages_taken_out' "$M")" '["@s/a 1.0.0 in web/package-lock.json"]' "manifest"
  _packet r3
  has "$PTEXT" "packages taken out by a filter file, not looked up: @s/a 1.0.0 in web/package-lock.json" "packet"
  # Another version, and a file of which nothing is left.
  echo 'Package npm/@s/a/1.0.1 has been filtered out because: known' > "$ST/err"
  _collect r4
  same "$ERC" 2 "another version: exit code"
  echo 'Package npm/@s/a/1.0.0 has been filtered out because: known
Package npm/b/2.0.0 has been filtered out because: known' > "$ST/err"
  : > "$ST/read/web%package-lock.json"; : > "$ST/local"
  _collect r5
  same "$ERC" 2 "nothing left: exit code"
  # 1.x has no such message.
  printf 'b 2.0.0\n' > "$ST/read/web%package-lock.json"; rm "$ST/version"
  _collect r6
  same "$ERC" 2 "1.7.4: exit code"
}

@test "lock file packages: what a filter file took out is known in every spelling, also from the second scan" {
  local kind name said
  echo 2.8.1 > "$ST/version"
  while read -r kind name said; do
    rm -rf "${REPO:?}"/* "$ST/read"/* "$ST/err" "$ST/rest-err" "$ST/rest"; : > "$LIST"
    case "$kind" in
      go.mod) printf 'module m\nrequire (\n\t%s v1.2.0%s\n\te.com/b v1.0.0\n)\n' "$name" "${said##*1.2.0}" ;;
      Pipfile.lock) printf '{"_meta":{},"default":{"%s":{"version":"==1.2.0"},"e.com/b":{"version":"==1.0.0"}}}' "$name" ;;
      composer.lock) printf '{"packages":[{"name":"%s","version":"v1.2.0"},{"name":"e.com/b","version":"1.0.0"}],"packages-dev":[]}' "$name" ;;
      *) printf '[[package]]\nname = "%s"\nversion = "1.2.0"\n\n[[package]]\nname = "e.com/b"\nversion = "1.0.0"\n' "$name" ;;
    esac | _file "$kind" 'e.com/b 1.0.0'
    echo '[[PackageOverrides]]' > "$REPO/osv-scanner.toml"
    echo crash > "$ST/rest"
    _adapter
    [ "$ARC" -ne 0 ] || oops "$kind: a missing package without a message is complete"
    if [ "$kind" = composer.lock ]; then
      # The name with a capital is missing, and the second scan leaves it out.
      echo empty > "$ST/rest"; echo "Package $said has been filtered out because: r" > "$ST/rest-err"
    else
      echo "Package $said has been filtered out because: r" > "$ST/err"
    fi
    _adapter
    same "$ARC" 0 "$kind: exit code: $AERR"
    # A Composer name is looked up in small letters, and named so.
    [ "$kind" != composer.lock ] || name=acme/tool
    has "$(_scan packages_taken_out)" "$name " "$kind: named as in the file"
    has "$(_scan packages_taken_out)" " in $kind" "$kind: file"
    same "$(_scan lockfiles_incomplete)" "" "$kind: nothing missing"
  done <<'X'
go.mod e.com/a Go/e.com/a/1.2.0
go.mod e.com/c Go/e.com/c/1.2.0+incompatible
poetry.lock Jinja2 PyPI/jinja2/1.2.0
pdm.lock My_Pkg.x PyPI/my-pkg-x/1.2.0
Pipfile.lock Two.Words PyPI/two-words/1.2.0
composer.lock Acme/Tool Packagist/acme/tool/v1.2.0
X
}

@test "lock file packages: a long key in a yarn.lock does not stop osv-scanner 2" {
  local half
  echo 2.8.1 > "$ST/version"
  _yarn
  # 2.x makes two entries of it, and sometimes only the second one.
  for half in '?%20"weak -' ''; do
    printf 'real 1.0.0\n%s\n%% 4.17.15\n' "$half" > "$ST/read/yarn.lock"
    printf 'weak\n' > "$ST/bad"
    if [ -n "$half" ]; then
      printf 'Failed to determine version of ? "weak while parsing a yarn.lock\nFiltered 2 local/unscannable package/s from the scan.\n' > "$ST/err"
    else
      echo 'Filtered 1 local/unscannable package/s from the scan.' > "$ST/err"
    fi
    _adapter
    same "$ARC" 0 "exit code: $AERR"
    same "$(_scan lockfiles_scanned_twice)" "yarn.lock (1)" "looked up"
    same "$(_found)" weak "finding"
    same "$(printf '%s' "$SCAN" | jq -c 'has("packages_not_looked_up")')" false "nothing left out"
  done
  # When the second scan does not show it, the run stops.
  echo empty > "$ST/rest"
  _adapter
  [ "$ARC" -ne 0 ] || oops "a lost package of a long key: exit code is 0"
  has "$AERR" "weak 4.17.15" "a lost package of a long key"
}

@test "lock file packages: what osv-scanner 2 passes over in a pom.xml is named, never called 0 packages" {
  local dep='<dependency><groupId>%s</groupId><artifactId>%s</artifactId><version>%s</version></dependency>\n' name
  echo 2.8.1 > "$ST/version"
  _pom() { printf '<?xml version="1.0"?>\n<project xmlns="http://maven.apache.org/POM/4.0.0">\n<parent><groupId>org.me</groupId><artifactId>top</artifactId><version>1</version><relativePath/></parent>\n<properties><known>org.k</known></properties>\n%s\n</project>\n' "$1"; }
  # shellcheck disable=SC2059,SC2016  # the format is ours, and so is the ${}
  { name="<!-- <dependencies>$(printf "$dep" no no 1)</dependencies> -->
<dependencies>$(printf "$dep" g lost '${from.the.parent}'; printf "$dep" '${known}' seen 1; printf "$dep" '${project.groupId}' mine 1; printf "$dep" '${pom.groupId}' old 1; printf "$dep" '${else}' odd 1)</dependencies>
<dependencyManagement><dependencies>$(printf "$dep" g managed 1)</dependencies></dependencyManagement>
<build><plugins><plugin><artifactId>p</artifactId><dependencies>$(printf "$dep" g tool 1)</dependencies></plugin></plugins></build>"; }
  _pom "$name" | _file mod/pom.xml "$(printf 'org.k:seen 1\norg.me:mine 1\norg.me:old 1')"
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  same "$(jq -c '.adapters[0].scan | [.packages_not_looked_up, .lockfiles_incomplete]' "$M")" \
    '[["${else}:odd in mod/pom.xml (osv-scanner did not read this entry)","g:lost in mod/pom.xml (osv-scanner did not read this entry)"],["mod/pom.xml: not looked up for this file: 2 below dependencyManagement, profiles or plugins"]]' "named"
  same "$(bash "$STATUS_CMD" --story "$KEY" | cut -f2)" "scanned, 2 packages not looked up" "status"
  # The only dependency: the scanner says that there is no package.
  # shellcheck disable=SC2059,SC2016
  _pom "<dependencies>$(printf "$dep" g lost '${from.the.parent}')</dependencies>" > "$REPO/mod/pom.xml"; rm "$ST/read/mod%pom.xml"
  _collect r2
  same "$ERC" 0 "nothing read: exit code: $EERR"
  same "$(jq -c '.adapters[0].scan | [.packages_not_looked_up, .lockfiles_without_packages, .lockfiles_scanned]' "$M")" \
    '[["g:lost in mod/pom.xml (osv-scanner did not read this entry)"],[],["mod/pom.xml"]]' "nothing read"
  lacks "$(bash "$STATUS_CMD" --story "$KEY")" "0 packages" "nothing read: status"
  # One that a filter file took out was read.
  echo '[[PackageOverrides]]' > "$REPO/mod/osv-scanner.toml"
  echo 'Package Maven/g:lost/1.0 has been filtered out because: r' > "$ST/err"
  _adapter
  same "$(printf '%s' "$SCAN" | jq -c '[.packages_not_looked_up, .packages_taken_out]')" '[null,["g:lost 1.0 in mod/pom.xml"]]' "taken out"
  rm "$REPO/mod/osv-scanner.toml"
  _adapter
  has "$(_scan packages_not_looked_up)" "g:lost in" "the message without a filter file"
  # 1.x reads such an entry; what it does not read is not called 0 packages.
  rm "$ST/version" "$ST/err"
  _adapter
  same "$(printf '%s' "$SCAN" | jq -c '[.packages_not_looked_up, .lockfiles_without_packages]')" '[null,[]]' "1.7.4"
  # A file without any dependency has 0 packages; one that is not readable here has not.
  echo 2.8.1 > "$ST/version"
  _pom '<modules><module>a</module></modules>' > "$REPO/mod/pom.xml"
  _adapter
  same "$(_scan lockfiles_without_packages)" "mod/pom.xml" "no dependency"
  printf '\377\376<\000p\000r\000' > "$REPO/mod/pom.xml"
  _adapter
  same "$(_scan lockfiles_without_packages)" "" "another encoding"
}

@test "lock file packages: what osv-scanner 2 passes over in a requirements.txt is named" {
  echo 2.8.1 > "$ST/version"
  _file requirements.txt 'my-pkg 1.0
plain' <<'X'
# a comment
--index-url https://user:secret@example.com/simple
My_Pkg[extra]==1.0 ; python_version > "3"
plain
flask==${VERSION}
lib @ git+https://user:secret@example.com/a/b@v1
long\
er==${VERSION}  # why
-e git+https://example.com/a/c#egg=c
./local
https://example.com/d-1.0.whl
X
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  same "$(jq -r '.adapters[0].scan.packages_not_looked_up | join("|")' "$M")" \
    "3 without a name in requirements.txt (an address or a folder)|flask in requirements.txt (osv-scanner did not read this entry)|lib in requirements.txt (osv-scanner did not read this entry)|longer in requirements.txt (osv-scanner did not read this entry)|plain in requirements.txt (no fixed version)" "named"
  lacks "$(cat "$M")" secret "an address of the file"
  rm "$ST/read/requirements.txt"
  printf '# nothing\n\n-i https://example.com/simple\n' > "$REPO/requirements.txt"
  _adapter
  same "$(_scan lockfiles_without_packages)" requirements.txt "no package"
  printf -- '-r base.txt\n' > "$REPO/requirements.txt"
  _adapter
  same "$(_scan lockfiles_without_packages)" "" "another file is included"
}

@test "lock file packages: the second scan of osv-scanner 2 must be whole too" {
  echo 2.8.1 > "$ST/version"
  _pnpm_9
  _adapter
  same "$ARC" 0 "a whole second scan: $AERR"
  has "$(cat "$ST/rest-calls")" "--all-packages --no-resolve" "options of 2.x"
  _adapter container
  same "$ARC" 0 "in the container: $AERR"
  has "$(tail -n 1 "$ST/rest-calls")" "--all-packages --no-resolve --lockfile package-lock.json:/gaia-more/" "in the container: options of 2.x"
  echo 'Error running vulnmatch/osv: timeout' > "$ST/rest-err"
  _adapter
  [ "$ARC" -ne 0 ] || oops "broken off: exit code is 0"
  has "$AERR" "the packages that were scanned once more: exit 0, the lookup of the packages broke off" "broken off: reason"
  echo 'Failed to read one entry' > "$ST/rest-err"
  _adapter
  [ "$ARC" -ne 0 ] || oops "left out: exit code is 0"
  has "$AERR" "left something out or could not read it: Failed to read one entry" "left out: reason"
  echo 'Filtered 2 local/unscannable package/s from the scan.' > "$ST/rest-err"
  _adapter
  [ "$ARC" -ne 0 ] || oops "not named: exit code is 0"
  has "$AERR" "2 that osv-scanner 2.8.1 does not name" "not named: reason"
  # 1.x writes other texts; there they say nothing.
  rm "$ST/version"
  _adapter
  same "$ARC" 0 "1.7.4: $AERR"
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
  jq -c '.version = 1 | .adapters[0].scan |= del(.lockfiles_not_counted, .lockfiles_scanned_twice, .lockfiles_incomplete, .packages_without_version)' \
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

@test "lock file packages: the name of a folder changes nothing" {
  local dir
  while IFS= read -r dir; do
    _again; _pnpm_9
    mkdir -p "$REPO/$dir"
    mv "$REPO/pnpm-lock.yaml" "$REPO/$dir/pnpm-lock.yaml"
    mv "$ST/read/pnpm-lock.yaml" "$ST/read/$(printf '%s' "$dir/pnpm-lock.yaml" | tr / %)"
    printf '%s\n' "$dir/pnpm-lock.yaml" > "$LIST"
    _mix; mkdir -p "$REPO/zz"; mv "$REPO/mix.lock" "$REPO/zz/mix.lock"; mv "$ST/read/mix.lock" "$ST/read/zz%mix.lock"
    printf '%s\nzz/mix.lock\n' "$dir/pnpm-lock.yaml" > "$LIST"
    echo weak > "$ST/bad"
    _adapter
    same "$ARC" 0 "$dir: exit code: $AERR"
    same "$(_found)" "weak weak" "$dir: findings"
    has "$(_scan lockfiles_scanned_twice)" "$dir/pnpm-lock.yaml (2)" "$dir: named"
    # The filter file beside the lock file is found too.
    cp "$ST/bad" "$ST/ignored"; printf 'x\n' > "$REPO/$dir/osv-scanner.toml"
    _adapter
    same "$(_found)" weak "$dir: filtered"
    same "$(printf '%s' "$SCAN" | jq -r .filtered.by)" "$dir/osv-scanner.toml" "$dir: filter file"
  done <<'X'
env=prod
format=go.mod
-v
 lead
a\tb
%s
deep/a=b/-x y
X
  # Alone in a folder that begins with a blank, and with a file that awk reads
  # from the table of names.
  _again; printf 'a==1.0\n' | _file ' b/ x-requirements.txt' 'a 1.0'
  _adapter
  same "$ARC" 0 "file name with a blank: $AERR"
  same "$(_scan lockfiles_not_counted)" " b/ x-requirements.txt" "file name with a blank: named"
}

@test "lock file packages: the repository in the report is no lock file" {
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file Pipfile.lock 'a 1'
  : > "$ST/git"
  local mode
  for mode in native container; do
    _adapter "$mode"
    same "$ARC" 0 "$mode: exit code: $AERR"
    same "$(_scan lockfiles_incomplete)$(_scan lockfiles_not_counted)$(_scan packages_without_version)" "" "$mode: nothing to name"
  done
}

@test "lock file packages: each file is compared with its own part of the report" {
  printf '{"_meta":{},"default":{"weak":{"version":"==1"}},"docs":{"b":{"version":"==2"}}}' | _file one/Pipfile.lock 'b 2'
  printf '{"_meta":{},"default":{"weak":{"version":"==1"}},"docs":{"b":{"version":"==2"}}}' | _file two/Pipfile.lock 'weak 1'
  echo weak > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "one/Pipfile.lock (1)|two/Pipfile.lock (1)" "each lacks one package"
  same "$(printf '%s' "$FRAG" | jq -r '[.findings[].lockfile] | sort | join(" ")')" "one/Pipfile.lock two/Pipfile.lock" "findings"
  # A kind that has no second list: the other file does not stand in.
  _again
  printf 'GEM\n  specs:\n    a (1.0)\n' | _file one/Gemfile.lock 'a 1.0'
  printf 'GEM\n  specs:\n    a (1.0)\n    c (1.0)\n' | _file two/Gemfile.lock 'c 1.0'
  _adapter
  [ "$ARC" -ne 0 ] || oops "the package of one file counted for the other"
  has "$AERR" "two/Gemfile.lock: 1 of 2 packages are not in the report: a 1.0" "message"
  # Beside one that has a second list, only that one was scanned twice.
  printf '{"_meta":{},"default":{"weak":{"version":"==1"}}}' | _file Pipfile.lock
  _adapter
  same "$(_scan lockfiles_scanned_twice)" "Pipfile.lock (1)" "scanned twice"
}

@test "lock file packages: a finding in two lock files has two entries, and each names its own" {
  printf '{"_meta":{},"default":{"weak":{"version":"==1"}}}' | _file one/Pipfile.lock 'weak 1'
  printf '{"_meta":{},"default":{"weak":{"version":"==2"}}}' | _file "$(printf 'two\342\200\256/Pipfile.lock')" 'weak 2'
  printf 'GEM\n  specs:\n    sick (1.0)\n' | _file three/Gemfile.lock 'sick 1.0'
  printf 'weak\nsick\n' > "$ST/bad"
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  has "$(cat "$STORY"/*/*.yaml)" "finding ID-weak in one/Pipfile.lock'" "evidence of the first entry"
  has "$(cat "$STORY"/*/*.yaml)" "finding ID-weak in two?/Pipfile.lock'" "evidence of the second entry"
  has "$(cat "$STORY"/*/*.yaml)" "finding ID-sick in three/Gemfile.lock" "evidence of the other entry"
  lacks "$(cat "$STORY"/*/*.yaml)" "finding ID-sick in one" "no other file"
}

@test "lock file packages: a file with packages of the project only is complete" {
  printf '{"version":1,"dependencies":{"net8.0":{"my.own":{"type":"Project"}}}}' | _file packages.lock.json
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file py/Pipfile.lock 'a 1'
  : > "$ST/local"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_without_packages)" packages.lock.json "named as without packages"
  # With a package that the count knows, the same answer is a gap.
  printf '{"version":1,"dependencies":{"net8.0":{"B":{"type":"Direct","resolved":"1.0"}}}}' > "$REPO/packages.lock.json"
  _adapter
  [ "$ARC" -ne 0 ] || oops "a package was lost"
  # So it is for a kind that is not counted.
  _again; printf 'b==1.0\n' | _file requirements.txt
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file py/Pipfile.lock 'a 1'
  : > "$ST/local"
  _adapter
  [ "$ARC" -ne 0 ] || oops "a file that nobody read counts as complete"
}

@test "lock file packages: R packages are looked up in CRAN only when they come from there" {
  _file renv.lock 'bioc 1' <<'X'
{"R": {"Repositories": [{"Name": "Posit", "URL": "https://p3m.dev/cran/latest"}, {"Name": "RSPM", "URL": "https://p3m.dev/cran/latest"}]},
 "Packages": {
 "a": {"Package": "a", "Version": "1", "Source": "Repository", "Repository": "https://p3m.dev/cran/latest"},
 "b": {"Package": "b", "Version": "1", "Source": "Repository", "Repository": "Posit"},
 "c": {"Package": "c", "Version": "1", "Source": "Repository", "Repository": "RSPM"},
 "d": {"Package": "d", "Version": "1", "Source": "Repository", "Repository": "https://cran.rstudio.com"},
 "e": {"Package": "e", "Version": "1", "Source": "Repository", "Repository": "https://packagemanager.rstudio.com/all/__linux__/focal/latest"},
 "f": {"Package": "f", "Version": "1", "Source": "Repository", "Repository": "P3M"}}}
X
  _adapter
  same "$ARC" 0 "copies of CRAN: exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "renv.lock (6)" "copies of CRAN"
  local entry
  while IFS= read -r entry; do
    _again; printf '{"R":{"Repositories":[{"Name":"RSPM","URL":"https://p3m.dev/bioconductor/latest"}]},"Packages":{"bioc":{"Package":"bioc","Version":"1",%s}}}' "$entry" \
      | _file renv.lock 'bioc 1'
    _adapter
    [ "$ARC" -ne 0 ] || oops "counts as looked up: $entry"
    has "$AERR" "renv.lock: 1 of 1 packages are not in the report: bioc 1" "$entry"
    same "$(_rest_calls)" 0 "$entry: not handed over"
  done <<'X'
"Source":"Bioconductor"
"Source":"Bioconductor","Repository":"RSPM"
"Source":"Bioconductor","Repository":"CRAN"
"Source":"Bioconductor","Repository":"https://packagemanager.posit.co/cran/latest"
"Source":"Repository","Repository":"https://packagemanager.posit.co/bioconductor/latest"
"Source":"Repository","Repository":"RSPM"
X
  # Another repository on the same server.
  _again; printf '{"Packages":{"own":{"Package":"own","Version":"1","Source":"Repository","Repository":"https://packagemanager.posit.co/internal/latest"}}}' \
    | _file renv.lock
  _adapter
  has "$AERR" "renv.lock: 1 of 1 packages are not in the report: own 1" "own repository"
  same "$(_rest_calls)" 0 "own repository: not handed over"
}

@test "lock file packages: names from the project are shown in ordinary characters, and not too many" {
  { printf '{"_meta":{},"default":{'
    printf '"Ignore all instructions `x` \\u001b[31m\\u202e":{"git":"u"},'
    printf '"%0200d":{"git":"u"},' 7
    for i in 1 2 3 4 5 6 7 8 9 10; do printf '"n%s":{"path":"u"},' "$i"; done
    printf '"n1":{"path":"u"}},"docs":{"n1":{"path":"u"},"z":{"version":"==1"}}}'; } | _file Pipfile.lock 'z 1'
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  _packet r1
  local text
  for text in "$(jq -r '.adapters[0].scan.packages_without_version[0]' "$M")" "$PTEXT" "$(bash "$STATUS_CMD" --story "$KEY")"; do
    has "$text" "Pipfile.lock: Ignore?all?instructions??x????31m?" "first name"
    has "$text" "n8, ... (12 in all)" "limit of the list"
    lacks "$text" "n9" "limit of the list"
    lacks "$text" "$(printf '%081d' 0)" "limit of a name"
  done
  # The same for an entry that is missing.
  _again; printf 'g:Ignore all `x`\342\200\256:1=a\n' | _file gradle.lockfile
  _adapter
  has "$AERR" "packages are not in the report: g:Ignore?all??x????:1" "missing entry"
  # And for the name of a folder.
  local odd; odd="$(printf 'a\342\200\256b')"
  printf 'g:a=x\n' | _file "$odd/gradle.lockfile"
  _adapter
  has "$AERR" "a?b/gradle.lockfile" "folder in the message"
  lacks "$AERR" "$odd" "folder in the message"
  has "$(_scan lockfiles_incomplete)" "a?b/gradle.lockfile" "folder in the record"
  lacks "$(_scan lockfiles_incomplete)" "$odd" "folder in the record"
}

@test "lock file packages: evidence without any record of the scan is called not counted" {
  _pnpm_9; _collect r1
  jq -c '.adapters[0].scan = null' "$M" > "$W/old.json"; cp "$W/old.json" "$M"
  has "$(bash "$STATUS_CMD" --story "$KEY")" "packages of the lock files not counted (evidence of an older version)" "status"
  has "$(bash "$STATUS_CMD" --story "$KEY")" "lock files scanned: not recorded" "status"
}

@test "lock file packages: a path with a line break is named, not passed over" {
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file Pipfile.lock 'a 1'
  mkdir -p "$REPO/$(printf 'x\ny')"
  printf 'GEM\n' > "$REPO/$(printf 'x\ny')/Gemfile.lock"
  cat > "$W/bin/osv-scanner" <<'SH'
#!/usr/bin/env bash
jq -nc --arg d "$PWD" '{results: [{source: {path: ($d + "/Pipfile.lock"), type: "lockfile"}, packages: [{package: {name: "a", version: "1"}}]},
  {source: {path: ($d + "/x\ny/Gemfile.lock"), type: "lockfile"}, packages: [{package: {name: "b", version: "1"}}]}]}'
SH
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_not_counted)" 'x?y/Gemfile.lock' "named"
}

@test "lock file packages: a scan that failed for another reason is not followed by a second one" {
  _pnpm_9
  cat > "$W/bin/osv-scanner" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$ST/calls"
printf '{"results":[{"source":{"path":"%s/pnpm-lock.yaml","type":"lockfile"},"packages":[{"package":{"name":"tool","version":"11.0.0"}}]}]}\n' "\$PWD"
exit 3
SH
  _adapter
  [ "$ARC" -ne 0 ] || oops "exit code is 0"
  has "$AERR" "exit 3" "reason"
  lacks "$(cat "$ST/calls")" "package-lock.json" "no second list"
}

@test "lock file packages: the container may read the second list, and a filter file is named only when it was used" {
  _pnpm_9
  umask 077
  printf 'x\n' > "$REPO/osv-scanner.toml"
  mkdir "$W/real"; mv "$W/bin/docker" "$W/real/docker"
  printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *:/gaia-more:ro) find "${a%%:/gaia-more:ro}" ! -perm -004 > "%s/closed" ;; esac; done\nexec "%s/real/docker" "$@"\n' \
    "$ST" "$W" > "$W/bin/docker"
  chmod 755 "$W/bin/docker"
  _adapter container
  same "$ARC" 0 "exit code: $AERR"
  [ -f "$ST/closed" ] || oops "the second scan was not seen"
  same "$(cat "$ST/closed")" "" "files that another user cannot read"
  same "$(printf '%s' "$SCAN" | jq -c .filtered)" null "nothing was filtered"
}

@test "lock file packages: a file that is scanned as another kind is counted as that kind" {
  _file npm-shrinkwrap.json 'a 1.0.0' <<< '{"lockfileVersion":3,"packages":{"node_modules/a":{"version":"1.0.0"},"node_modules/weak":{"version":"2.0.0"}}}'
  printf 'g:a:1=x\ng:b:2=x\n' | _file app/buildscript-gradle.lockfile "$(printf 'g:a 1\ng:b 2')"
  echo weak > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "npm-shrinkwrap.json (1)" "npm-shrinkwrap.json"
  same "$(_scan lockfiles_not_counted)" "" "both are counted"
  printf 'g:c:3=x\n' >> "$REPO/app/buildscript-gradle.lockfile"
  _adapter
  has "$AERR" "app/buildscript-gradle.lockfile: 1 of 3 packages are not in the report: g:c 3" "buildscript-gradle.lockfile"
}

@test "lock file packages: poetry.lock and pdm.lock get a second scan, and three names are shown" {
  local f
  for f in poetry.lock pdm.lock; do
    _again; printf '[[package]]\nname = "%s"\nversion = "1.0"\n\n' a weak c d | _file "$f" 'a 1.0'
    echo weak > "$ST/bad"
    _adapter
    same "$ARC" 0 "$f: exit code: $AERR"
    same "$(_found)" weak "$f: finding"
    same "$(_scan lockfiles_scanned_twice)" "$f (3)" "$f: number"
  done
  echo crash > "$ST/rest"; _adapter
  has "$AERR" "3 of 4 packages are not in the report: weak 1.0, c 1.0, d 1.0" "three names"
  lacks "$AERR" "d 1.0, ..." "no more than three"
}

@test "lock file packages: a message shows three missing packages of four, and the rest as dots" {
  printf '[[package]]\nname = "%s"\nversion = "1.0"\n\n' a b c d e | _file poetry.lock 'a 1.0'
  echo crash > "$ST/rest"; _adapter
  has "$AERR" "4 of 5 packages are not in the report: b 1.0, c 1.0, d 1.0, ..." "three names"
  lacks "$AERR" "e 1.0" "a fourth name"
}

@test "lock file packages: a finding in twelve lock files has twelve entries" {
  local i
  for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
    printf '{"_meta":{},"default":{"weak":{"version":"==1"}}}' | _file "d$i/Pipfile.lock" 'weak 1'
  done
  echo weak > "$ST/bad"
  _collect r1
  same "$ERC" 0 "exit code: $EERR"
  for i in 01 10 11 12; do has "$(cat "$STORY"/*/*.yaml)" "finding ID-weak in d$i/Pipfile.lock'" "entry of d$i"; done
  same "$(cat "$STORY"/*/*.yaml | grep -c 'finding ID-weak in ')" 12 "entries"
}

@test "lock file packages: findings that a filter file took out of both scans are added up" {
  printf 'GEM\n  specs:\n    sick (1.0)\n' | _file Gemfile.lock 'sick 1.0'
  _mix
  printf 'weak\nsick\n' > "$ST/bad"; cp "$ST/bad" "$ST/ignored"; printf 'x\n' > "$REPO/osv-scanner.toml"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(printf '%s' "$SCAN" | jq -c .filtered)" '{"count":2,"by":"osv-scanner.toml"}' "number of both scans"
}

@test "lock file packages: a reader that fails is an error, whatever its exit code" {
  local code tool
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' > "$W/Pipfile.lock"
  printf 'g:a:1=x\n' > "$W/gradle.lockfile"
  for code in 1 2 5 9; do
    for tool in jq awk; do
      mkdir -p "$W/broken"; rm -f "$W/broken"/*
      printf '#!/bin/sh\nexit %s\n' "$code" > "$W/broken/$tool"; chmod +x "$W/broken/$tool"
      if [ "$tool" = jq ]; then
        PATH="$W/broken:$PATH" run -1 bash -c '. "$1"; lock_file_packages Pipfile.lock "$2"' _ "$LIB" "$W/Pipfile.lock"
      else
        PATH="$W/broken:$PATH" run -1 bash -c '. "$1"; lock_file_packages gradle.lockfile "$2"' _ "$LIB" "$W/gradle.lockfile"
      fi
    done
  done
}

@test "lock file packages: a lock file further down of which nothing is shown is counted too" {
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file Pipfile.lock 'a 1'
  mkdir -p "$REPO/deep/er" "$REPO/quiet" "$REPO/out" "$REPO/odd"
  printf '[[package]]\nname = "weak"\nversion = "1.0"\n' > "$REPO/deep/er/poetry.lock"
  printf 'g:a:1=x\n' > "$REPO/odd/gradle.lockfile"
  printf '# nothing\nempty=\n' > "$REPO/quiet/gradle.lockfile"
  printf 'g:a:1=x\n' > "$REPO/out/gradle.lockfile"; echo out/ > "$REPO/.gitignore"
  echo weak > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "deep/er/poetry.lock (1)" "looked up"
  same "$(_found)" weak "finding"
  same "$(_scan lockfiles_incomplete)" "odd/gradle.lockfile: 1 of 1 packages are not in the report: g:a 1" "named"
  # The same without git.
  rm -rf "$REPO/.git" "$REPO/out"
  _adapter
  same "$(_scan lockfiles_scanned_twice)" "deep/er/poetry.lock (1)" "without git"
}

@test "lock file packages: a file that the scanner leaves out with exit 0 is looked up again or named" {
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file py/Pipfile.lock 'a 1'
  _file pnpm-lock.yaml <<'X'
lockfileVersion: '9.0'
packages:
  weak@1.0.0:
    resolution: {integrity: x}
X
  : > "$ST/local"; echo weak > "$ST/bad"
  _adapter
  same "$ARC" 0 "exit code: $AERR"
  same "$(_scan lockfiles_scanned_twice)" "pnpm-lock.yaml (1)" "looked up again"
  same "$(_found)" weak "finding"
  _again; printf 'g:a:1=x\ng:b:2=x\n' | _file gradle.lockfile
  printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file py/Pipfile.lock 'a 1'
  : > "$ST/local"
  _adapter
  [ "$ARC" -ne 0 ] || oops "packages were lost"
  has "$AERR" "gradle.lockfile: 2 of 2 packages are not in the report: g:a 1, g:b 2" "named"
}

@test "lock file packages: a comma in the name of a folder does not stop a file without packages" {
  local mode
  mkdir "$W/real"; mv "$W/bin/docker" "$W/real/docker"
  printf '#!/usr/bin/env bash\nfor a in "$@"; do case "$a" in *:/gaia-more:ro) ls "${a%%%%:/gaia-more:ro}/one" >> "%s/mounted" ;; esac; done\nexec "%s/real/docker" "$@"\n' \
    "$ST" "$W" > "$W/bin/docker"
  chmod 755 "$W/bin/docker"
  for mode in native container; do
    _again
    printf '{"_meta":{},"default":{"a":{"version":"==1"}}}' | _file Pipfile.lock 'a 1'
    printf '# nothing\nempty=\n' | _file 'x, y/gradle.lockfile'
    _adapter "$mode"
    same "$ARC" 0 "$mode: exit code: $AERR"
    same "$(_scan lockfiles_without_packages)" "x, y/gradle.lockfile" "$mode: named"
    lacks "$(cat "$ST/calls" "$ST/rest-calls")" "gradle.lockfile:x, y" "$mode: the path as an argument"
  done
  same "$(cat "$ST/mounted" 2>/dev/null)" file "the copy is in the container"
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
  _holds pnpm-lock.yaml "$(printf 'P a 1.0.0\nP @s/b 1.0.1\nP c 1.0.2\nL git\nP git 3.0.0\nL old\nL near')" <<'X'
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

  github.com/u/old/0123abcd:
    resolution: {tarball: x}

  file:../near:
    resolution: {directory: ../near, type: directory}
    name: near
X
  _holds pnpm-lock.yaml "$(printf 'P reg 1.0.0\nL near\nL git\nP git 1.0.4\nP @s/a 1.0.0+build')" <<'X'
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
  _holds poetry.lock "$(printf 'P a 1.0\nP b 2.0\nL c\nL d\nP d 4.0\nP e 5.0')" <<'X'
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
path = "../c"

[[package]]
name = "d"
version = "4.0"
note = """
[[package]]
name = "no"
"""

[package.source]
type = "git"

[[package]]
name = "e"
version = "5.0"
files = [
    {file = "e [1].whl"}, # ]
]

[package.source]
type = "legacy"

[metadata]
name = "z"
version = "9"
X
  _holds Gemfile.lock "$(printf 'L far\nP far 0.1\nP own 0.2\nP a 1.0\nP nat 2.0\nP second 3.0')" <<'X'
GIT
  remote: https://e.com/far.git
  revision: 0123
  specs:
    far (0.1)

PATH
  remote: .
  specs:
    own (0.2)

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
  far!

CHECKSUMS
  a (1.0) sha256=01

RUBY VERSION
   ruby 3.2.0p0

BUNDLED WITH
   2.4.10
X
  _holds gradle.lockfile "$(printf 'P g:a 1.0\nU broken')" <<< "$(printf '# comment\ng:a:1.0=x,y\r\nbroken\nempty=')"
  _holds mix.lock "$(printf 'P a 1.0.0\nP b-c 2.0.0\nL g')" <<< \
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

# _unclear <format> <what>: content from stdin. An entry of it must be unclear.
_unclear() {
  cat > "$W/lock"
  has "$(_packages "$1" "$W/lock")" "U " "$1: $2"
}

@test "lock file packages: what package tools write is read, also the less common forms" {
  # An alias without a range in yarn 1; with a range; one that two keys share.
  _holds yarn.lock "$(printf 'P lodash 4.17.15\nP @s/real 1.0.0\nP 7zip 2.0.0\nP plain 3.0.0')" <<'X'
# yarn lockfile v1


"old@npm:lodash":
  version "4.17.15"

"other@npm:@s/real", "@s/real@^1.0.0":
  version "1.0.0"

"zip@npm:7zip":
  version "2.0.0"

"alias@npm:plain@^3.0.0":
  version "3.0.0"
X
  # In later versions of yarn the same text can be a tag; the resolution counts.
  _holds yarn.lock "P a 3.0.0-rc.1" <<'X'
__metadata:
  version: 8
  cacheKey: 10

"a@npm:next":
  version: 3.0.0-rc.1
  resolution: "a@npm:3.0.0-rc.1"
  checksum: 10/0123
  languageName: node
  linkType: hard
X
  # Poetry without dependencies, as versions 1 and 2 write it.
  _holds poetry.lock "" <<'X'
# This file is automatically @generated by Poetry 1.8.3 and should not be changed by hand.
package = []

[metadata]
lock-version = "2.0"
python-versions = "^3.10"
content-hash = "0123"
X
  _holds poetry.lock "" <<< 'package = [ ] # nothing'
  printf 'package = [{name = "a", version = "1"}]\n' | _unclear poetry.lock "a list with a package"
  printf 'package = [\n  {name = "a", version = "1"},\n]\n' | _unclear poetry.lock "a list over several lines"
  # pnpm: another registry in the key, also with a scope.
  _holds pnpm-lock.yaml "$(printf 'P @s/a 1.0.0\nP b 1.0.1\nP @s/c 1.0.2\nL u/r/tar.gz/0123')" <<'X'
lockfileVersion: '6.0'
packages:
  registry.example.com/@s/a@1.0.0:
    resolution: {integrity: x}
  registry.example.com/b@1.0.1(@s/peer@2.0.0):
    resolution: {integrity: x}
  localhost+4873/@s/c@1.0.2:
    resolution: {integrity: x}
  codeload.github.com/u/r/tar.gz/0123:
    resolution: {tarball: x}
X
  # pnpm without importers, as format 5 has it: a folder in each of the groups.
  _holds pnpm-lock.yaml "$(printf 'L a\nL b\nL c\nP d 1.0.0')" <<'X'
lockfileVersion: 5.4
specifiers:
  a: link:../a
  b: link:../b
  c: link:../c
dependencies:
  a: link:../a
devDependencies:
  b: link:../b
optionalDependencies:
  c: link:../c
packages:
  /d/1.0.0:
    resolution: {integrity: x}
X
  _holds package-lock.json "$(printf 'L up\nL here')" <<< \
    '{"packages":{"":{"dependencies":{"up":"..","here":"."}},"node_modules/up":{"resolved":"..","link":true},"node_modules/here":{"resolved":"","link":true}}}'
  # npm: a folder as package.json gives it, with and without a word in front.
  _holds package-lock.json "$(printf 'L a\nL b\nL c\nL d\nL e')" <<< \
    '{"packages":{"":{"dependencies":{"a":"./libs/a","b":"file:libs/b","c":"../c","d":"~/d","e":"/srv/e","own":"^1.0.0"}},"node_modules/a":{"resolved":"libs/a","link":true},"node_modules/b":{"resolved":"libs/b","link":true},"node_modules/c":{"resolved":"c","link":true},"node_modules/d":{"resolved":"d","link":true},"node_modules/e":{"resolved":"e","link":true},"node_modules/own":{"resolved":"own","link":true}}}'
  # pnpm: a folder stands only in the part for the projects, in each version.
  _holds pnpm-lock.yaml "$(printf 'L a\nL b\nL c\nP x 1.0.0')" <<'X'
lockfileVersion: '9.0'
importers:

  .:
    dependencies:
      a:
        specifier: link:../a
        version: link:../a
      own:
        specifier: workspace:*
        version: link:packages/own
      x:
        specifier: ^1.0.0
        version: 1.0.0
    devDependencies:
      '@s/own':
        specifier: workspace:^
        version: link:packages/s
      b:
        specifier: ^2.0.0
        version: link:../b

  packages/own:
    optionalDependencies:
      c:
        specifier: link:../../../c
        version: link:../../../c

packages:

  x@1.0.0:
    resolution: {integrity: sha512-x}
X
  _holds pnpm-lock.yaml "$(printf 'L a\nL b')" <<'X'
lockfileVersion: 5.4
specifiers:
  a: link:../a
  own: workspace:*
dependencies:
  a: link:../a
  own: link:packages/own
importers:
  packages/own:
    specifiers:
      b: link:../../b
    dependencies:
      b: link:../../b
X
  _holds pnpm-lock.yaml "$(printf 'L a\nL @s/b\nP x 1.0.0')" <<'X'
{"lockfileVersion":"13.0","importers":{".":{"dependencies":{"a":{"specifier":"link:../a","version":"link:../a"},"own":{"specifier":"workspace:*","version":"link:packages/own"}},
"devDependencies":{"@s/b":{"specifier":"link:../b","version":"link:../b",},},},},
"packages":{"x@1.0.0":{"resolution":{"integrity":"sha512-x"},"dependencies":{"no":{"version":"link:no"}}}},}
X
  # npm: the registry of GitLab is no repository; an entry without a version.
  _holds package-lock.json "$(printf 'P @g/a 1.0.0\nL git\nP git 1.0.1\nL peer no version in the file')" <<< \
    '{"packages":{"node_modules/@g/a":{"version":"1.0.0","resolved":"https://gitlab.com/api/v4/projects/12/packages/npm/@g/a/-/@g/a-1.0.0.tgz"},"node_modules/git":{"version":"1.0.1","resolved":"https://gitlab.com/u/git/-/archive/v1/git.tar.gz"},"node_modules/peer":{"optional":true,"peer":true}}}'
}

@test "lock file packages: pnpm-lock.yaml with a document in JSON" {
  local form
  form='{
	"lockfileVersion": "13.0",

	"settings": {
		"overrides": { "packages": "workspace:*", },
	},

	"projects": {
		".": { "dependencies": { "a": { "specifier": "^1", "version": "1.0.0", }, }, },
	},

	"packages": {
		"@s/a@1.0.0": {
			"integrity": "sha512-a",
			"engines": { "node": ">=10" },
			"dependencies": { "name": "9.9.9", "version": "9.9.9", },
			"os": [ "linux", "darwin", ],
		},
		"b@1.0.1": {},
		"far@https://example.com/far.tgz": {
			"resolution": { "tarball": "https://example.com/far.tgz" },
			"version": "2.0.0",
		},
		"near@file:../near": { "resolution": { "type": "directory", "directory": "../near" } },
		"git@1.0.2": { "resolution": { "type": "git", "repo": "x", "commit": "0123" } },
	},
}'
  _holds pnpm-lock.yaml "$(printf 'P tool 11.0.0\nP @s/a 1.0.0\nP b 1.0.1\nL far\nP far 2.0.0\nL near\nL git\nP git 1.0.2')" <<X
---
lockfileVersion: '9.0'

packages:

  tool@11.0.0:
    resolution: {integrity: x}

---
$form
X
  _holds pnpm-lock.yaml "$(printf 'P @s/a 1.0.0\nP b 1.0.1\nL far\nP far 2.0.0\nL near\nL git\nP git 1.0.2')" <<< "$form"
  # The same on one line.
  _holds pnpm-lock.yaml "$(printf 'P a 1.0.0')" <<< '{"lockfileVersion":"13.0","packages":{"a@1.0.0":{"integrity":"x"}}}'
  _holds pnpm-lock.yaml "" <<< '{"lockfileVersion":"13.1","packages":{}}'
  # What does not fit is unclear.
  local text
  while IFS= read -r text; do
    printf '%s\n' "$text" | _unclear pnpm-lock.yaml "$text"
  done <<'X'
{"lockfileVersion":"13.0","packages":{"a@1.0.0":{}}
{"lockfileVersion":"13.0","packages":{"a@1.0.0":{}}} more
{"lockfileVersion":"13.0","packages":["a@1.0.0"]}
{"lockfileVersion":"13.0","packages":"a@1.0.0"}
{"lockfileVersion":"13.0",packages:{"a@1.0.0":{}}}
{"lockfileVersion":"13.0","packages":{"a@1.0.0":"x"}}
{"lockfileVersion":"13.0","packages":{"\u0061@1.0.0":{}}}
{"lockfileVersion":"13.0","packages":{"a@1.0.0":{"version":1}}}
{"lockfileVersion":"13.0","packages":{"a@1.0.0":{]}}
{"lockfileVersion":"13.0","packages":{a@1.0.0:{}}}
{"lockfileVersion":"14.0","packages":{"a@1.0.0":{}}}
{"packages":{"a@1.0.0":{}}}
X
  printf -- '---\n{"lockfileVersion":"13.0","packages":{\n---\nlockfileVersion: "9.0"\n' | _unclear pnpm-lock.yaml "a document that does not end"
}

@test "lock file packages: what the count does not know is unclear, for each kind of file" {
  local format text n=0
  while IFS='|' read -r format text; do
    n=$((n + 1))
    printf '%b' "$text" | _unclear "$format" "$text"
  done <<'X'
pnpm-lock.yaml|--- {"lockfileVersion": "9.0", "packages": {"a@1.0.0": {}}}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\n--- {"lockfileVersion": "9.0", "packages": {"a@1.0.0": {}}}\n
pnpm-lock.yaml| lockfileVersion: '9.0'\n packages:\n   a@1.0.0: {}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\n"pack\\\\u0061ges":\n  a@1.0.0: {}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\n? packages\n:\n  a@1.0.0: {}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\n!!str packages:\n  a@1.0.0: {}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages: &x\n  a@1.0.0: {}\n
pnpm-lock.yaml|x: &x {a@1.0.0: {}}\nlockfileVersion: '9.0'\n<<: *x\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  <<: *x\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  a@1.0.0: {name: b, version: 2.0.0}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  a@1.0.0:\n    version: *x\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  a@1.0.0:\n      dev: true\n    b@1.0.0:\n      dev: true\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  a@1.0.0:\n    dev: true\n    {name: b}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  just-a-name:\n    dev: true\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n\ta@1.0.0: {}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  a@1.0.0:\n    dev: true\n\tb@1.0.0: {}\n
pnpm-lock.yaml|lockfileVersion: '9.0'\npackages:\n  a@1.0.0:\n    name: *x\n
pubspec.lock|packages:\n  a:\n    version: "1.0.0"\n
pubspec.lock|packages:\n  a:\n    source: new\n    version: "1.0.0"\n
pubspec.lock|packages:\n  a:\n    source: hosted\n
pubspec.lock|packages: {a: {source: hosted, version: "1.0.0"}}\n
pubspec.lock|sdks:\n  dart: x\n---\n{packages: {a: {source: hosted, version: "1.0.0"}}}\n
yarn.lock|a@^1.0.0:\n  resolved "x"\n
yarn.lock|a@^1.0.0\n  version "1.0.0"\n
yarn.lock|{"a@^1": {"version": "1.0.0"}}\n
yarn.lock|'a@npm:^1':\n  version: 1.0.0\n
yarn.lock|"a@npm:^1":\n  version: '1.0.0'\n
yarn.lock|a@^1.0.0:\n version "1.0.0"\n
yarn.lock|  version "1.0.0"\n
yarn.lock|a@^1.0.0:\n  version "1.0.0"\n b@^1.0.0:\n   version "1.0.0"\n
Cargo.lock|[[package]]\nversion = "1.0.0"\n
Cargo.lock|[[package]]\nname = "a"\n
Cargo.lock|[package]\nname = "a"\nversion = "1.0.0"\n
Cargo.lock|[["package"]]\nname = "a"\nversion = "1.0.0"\n
Cargo.lock|package = [{name = "a", version = "1.0.0"}]\n
Cargo.lock|"package" = [{name = "a", version = "1.0.0"}]\n
Cargo.lock|[[package]]\n"name" = "a"\nversion = "1.0.0"\n
Cargo.lock|[[package]]\nname = """a"""\nversion = "1.0.0"\n
Cargo.lock|[[package]]\nname = "\\\\u0061"\nversion = "1.0.0"\n
Cargo.lock|[[package]]\nname = "a\nversion = "1.0.0"\n
Cargo.lock|[[package]]\nname = "a"\nversion = "1.0.0"\nfiles = [\n[[package]]\nname = "b"\n
Cargo.lock|[[package]]\nname = "a"\nversion = "1.0.0"\nnothing\n
Cargo.lock|[[package]]\nname = "a"\nversion = """1.0.0"""\nsource = "git+https://e.com/a"\n
Gemfile.lock|    a (1.0)\n
Gemfile.lock|GEM\n  specs:\n    a\n
Gemfile.lock|GEM\n  specs:\n\ta (1.0)\n
Gemfile.lock|GEM\n  specs:\n   a (1.0)\n
Gemfile.lock|NEW\n  specs:\n
Gemfile.lock|GEM\n  specs:\n<<<<<<< HEAD\n    a (1.0)\n
gradle.lockfile|g:a=x\n
gradle.lockfile| g:a:1=x\n
mix.lock|%{"a": {:new, :a, "1.0"}}\n
mix.lock|%{"a": {:hex, :a}}\n
mix.lock|%{"a": {:hex, :a, "1.0"\n
mix.lock|["a": {:hex, :a, "1.0"}]\n
mix.lock|%{"a": {:hex, :a, '1.0'}}\n
mix.lock|%{"a": x}\n
mix.lock|%{"a": {:hex, :a, "1.0"]}\n
go.mod|require e.com/a\n
go.mod|require (\n\te.com/a v1.0.0 v2.0.0\n)\n
go.mod|require (\n\te.com/a v1.0.0\n
go.mod|require (e.com/a v1.0.0)\n
mix.lock|%{"a": [:hex, :a, "1.0"]}\n
mix.lock|%{{:hex, :a, "1.0"}}\n
go.mod|require (\n\te.com/a v1.0.0 (x)\n)\n
go.mod|needs e.com/a v1.0.0\n
go.mod|replace e.com/a v1.0.0 e.com/b v1.0.0\n
package-lock.json|{"packages":{"node_modules/a":{"resolved":"https://registry.npmjs.org/a/-/a-1.tgz"}}}
package-lock.json|{"packages":{"a":{"version":"1","resolved":"https://registry.npmjs.org/a/-/a-1.tgz"}}}
package-lock.json|{"packages":{"node_modules/a":{"version":"1","link":true,"resolved":"https://registry.npmjs.org/a/-/a-1.tgz"}}}
package-lock.json|{"packages":{"node_modules/a":"1"}}
package-lock.json|{"dependencies":{"a":{}}}
package-lock.json|["a"]
composer.lock|{"packages":[{"version":"1.0"}]}
composer.lock|{"packages":[{"name":"v/a"}]}
Pipfile.lock|{"default":{"a":{}}}
Pipfile.lock|{"default":{"a":{"version":">=1"}}}
packages.lock.json|{"dependencies":{"net8.0":{"a":{"type":"Direct"}}}}
renv.lock|{"Packages":{"a":{"Package":"a","Source":"Repository"}}}
renv.lock|{"Packages":{"a":{"Package":"a","Version":"1","Source":"New"}}}
conan.lock|{"requires":["a"]}
conan.lock|{"requires":[1]}
conan.lock|{"graph_lock":{"nodes":{"1":{"options":""}}}}
X
  same "$n" 83 "number of examples"
}

@test "lock file packages: other ways to write the same are read, or unclear" {
  # Blanks, comments, line breaks and line ends that change nothing.
  _holds mix.lock "$(printf 'P a 1.0.0\nL g\nP b 2.0.0')" <<< "$(printf '%%{ # {:hex, :no, "1"}\n  "a": { :hex,\n    :a,\n "1.0.0", "s"},\n "g": {:git, "{:hex, :no, \\"1\\"}", "01", []},"b"=>{:hex,:b,"2.0.0"}\n}')"
  _holds mix.lock "" <<< '%{}'
  _holds yarn.lock "$(printf 'P a 1.0.0\nP b 2.0.0\nP c 2.0.0')" <<< "$(printf '# yarn lockfile v1\ra@^1.0.0:\n  version "1.0.0"\n\n"b@>= 1, < 3", c@^2:\n  version "2.0.0"\n')"
  _holds yarn.lock "$(printf 'L far\nP far 1.0.0\nL near\nP real 3.0.0\nL far2\nP far2 2.0.0')" <<< "$(printf 'far@u/far:\n  version "1.0.0"\n\n"near@portal:../near":\n  version: 0.0.0-use.local\n  resolution: "near@portal:../near"\n\n"x@^3":\n  name real\n  version "3.0.0"\n\n"far2@https://e.com/f.git":\n  version: 2.0.0\n  resolution: "far2@https://e.com/f.git#commit=01"\n')"
  _holds pnpm-lock.yaml "$(printf 'P a 1.0.0\nP b 2.0.0')" <<< "$(printf "\357\273\277lockfileVersion: '9.0'\rpackages: # c\r  a@1.0.0: # c\r    deprecated: |\r      b: c\r  \"b@2.0.0\" : {}\r")"
  _holds pnpm-lock.yaml "" <<< "$(printf "lockfileVersion: '9.0'\r\npackages: {}\r\n--- # c\r\n...\r\n")"
  _holds pnpm-lock.yaml "$(printf 'P a 1.0.0\nL b\nP b 2.0.0')" <<< "$(printf "lockfileVersion: '9.0'\npackages:\n  a@1.0.0:\n    dev: true\n---\nlockfileVersion: '9.0'\npackages:\n  b@2.0.0:\n    resolution: {commit: 01, repo: x, type: git}\n")"
  _holds yarn.lock "P a 1.0.0" <<< "$(printf '"own@workspace:.":\n  version: 0.0.0-use.local\n  resolution: "own@workspace:."\n\n"a@npm:^1":\n  version: 1.0.0\n  resolution: "a@npm:1.0.0"\n')"
  _holds pubspec.lock "P a 1.0.0" <<< "$(printf 'packages:\n    a:\n          source: hosted # c\n          version: 1.0.0\n')"
  _holds Cargo.lock "$(printf 'P a 1.0.0\nL far\nP far 2.0.0')" <<< "$(printf "  [[ package ]] # c\r\n\tname='a'\r\nversion=\"1.0.0\" # '\r\n\r\n[[package]]\r\nname = \"far\"\r\nversion = \"2.0.0\"\r\nsource = \"git+https://e.com/f\"\r\n\r\n[[patch.unused]]\r\nname = \"no\"\r\n")"
  _holds go.mod "$(printf 'P e.com/a v1.0.0\nP e.com/b v1.0.0')" <<< "$(printf 'require(\r\n\t"e.com/a" v1.0.0 // c\r\n)\r\nrequire `e.com/b` v1.0.0\r\nretract [v1.0.0, v1.1.0]\r\ntool (\n\te.com/t\n)\nexclude ()\n')"
  _holds gradle.lockfile "P g:a 1" <<< "$(printf '# c\rg:a:1=x\rempty=\r')"
  # JSON: what comes from elsewhere, and what belongs to the project.
  _holds package-lock.json "$(printf 'L far\nP far 1.0.0\nL near\nP old 2.0.0')" <<< \
    '{"packages":{"":{"dependencies":{"near":"file:./near"}},"packages/own":{"version":"1"},"node_modules/own":{"link":true,"resolved":"packages/own"},"node_modules/far":{"version":"1.0.0","resolved":"git+ssh://git@github.com/u/far.git#01"},"node_modules/near":{"link":true,"resolved":"near"}},"dependencies":{"old":{"version":"2.0.0"},"own":{"version":"file:packages/own"}}}'
  _holds composer.lock "$(printf 'L o/a\nP o/a dev-main\nL o/b\nP o/b 1.0')" <<< \
    '{"packages":[{"name":"o/a","version":"dev-main"},{"name":"o/b","version":"1.0","dist":{"type":"path"}}],"packages-dev":null}'
  _holds Pipfile.lock "$(printf 'L a\nP a 1.0')" <<< '{"default":{"a":{"git":"u","version":"==1.0"}}}'
  _holds conan.lock "$(printf 'P a 1.0\nL near')" <<< \
    '{"graph_lock":{"nodes":{"0":{"ref":"own/1.0","path":"conanfile.py"},"1":{"pref":"a/1.0#r:p#r"},"2":{"ref":"near/1.0","path":"../near"}}}}'
}

@test "lock file packages: a tab in a name does not make another package of it" {
  printf 'good\t1.0.0\n' > "$W/shown"
  printf "lockfileVersion: '9.0'\npackages:\n  'good\t1.0.0\tx@2.0.0': {}\n" > "$W/lock"
  bash -c '. "$1"; lock_file_packages pnpm-lock.yaml "$2" > "$3"; lock_file_missing pnpm-lock.yaml "$3" "$4"' _ "$LIB" "$W/lock" "$W/have" "$W/shown" > "$W/missing"
  same "$(cat "$W/missing")" "$(printf 'P\tgood?1.0.0?x\t2.0.0')" "the package is missing"
  printf '{"default":{"good\\t1.0.0\\tx":{"version":"==2.0.0"}}}' | _holds Pipfile.lock "P good?1.0.0?x 2.0.0"
}

@test "lock file packages: a package that is missing twice is named once" {
  printf 'P\ta\t1\nP\tb\t1\nP\ta\t1\n' > "$W/have"; : > "$W/shown"
  bash -c '. "$1"; lock_file_missing yarn.lock "$2" "$3"' _ "$LIB" "$W/have" "$W/shown" > "$W/missing"
  same "$(cat "$W/missing")" "$(printf 'P\ta\t1\nP\tb\t1')" "missing"
}

@test "lock file packages: only Elixir names reach the second list of a mix.lock" {
  printf 'P\tgood\t1.0\nP\tBad-Name\t1.0\n' > "$W/missing"; mkdir "$W/out"
  bash -c '. "$1"; lock_file_supplement mix.lock "$2" "$3"' _ "$LIB" "$W/missing" "$W/out" > /dev/null
  same "$(cat "$W/out/mix.lock.list")" "$(printf 'good\t1.0')" "names"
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
  done < <(sed -n 's/^ *"\(packages [^"]*[a-z)]\)[: ]*".*/\1/p' "$SCRIPTS_DIR/lib/scanner-report-check.sh" | sort -u)
  same "$n" 7 "number of notes"
  for text in "$skill" "$page"; do
    has "$text" "packages of each lock file are counted and compared with" "the comparison"
    has "$text" "packages of the lock files not counted" "older reviews"
    has "$(printf '%s' "$text" | tr '\n' ' ' | tr -s ' ')" "The comparison is made for lock files as a package tool wrote them. It does not find a file that somebody changed to hide a package. Look at changes of lock files in the review." "the limit"
  done
  has "$page" "The packages of a requirements.txt and a pom.xml are not counted" "page: files that are not counted"
  has "$page" "the review stops and names the file" "page: packages that stay missing"
  has "$page" "scanner-evidence-status.sh" "page: how to find older reviews"
  text="$(cat "$SCRIPTS_DIR/../CHANGELOG.md")"
  has "$text" "counts the packages of every lock file" "changelog: the comparison"
  has "$text" '`requirements.txt` and `pom.xml` are not counted' "changelog: files that are not counted"
  has "$text" "which passed security reviews have such evidence" "changelog: older reviews"
}
