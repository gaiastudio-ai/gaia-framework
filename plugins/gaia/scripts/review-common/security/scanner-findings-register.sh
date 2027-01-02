#!/usr/bin/env bash
# scanner-findings-register.sh — write scanner findings to the findings register.
#
# Reads a completed scanner evidence manifest and, for each adapter fragment
# with findings, adds a register entry via register-write.sh.
#
# Two findings are the same only when the same tool reported them in the same
# review run for the same commit and everything it said about them is equal.
# So findings of one rule in two places have two entries, and the same evidence
# again writes nothing: an entry that is there already is left as it is, also
# when it was resolved. The hash of the whole fragment is no part of the rule,
# because a tool may write the name of a temporary folder into its report.
# Findings that are equal within one scan are counted, and each has its own
# entry that names its number.
#
# A finding marked in_diff: false lies on a line the story did not add or
# change; it stays in the fragment as evidence but is not registered against
# the story.
#
# Usage:
#   scanner-findings-register.sh --story <key> --manifest <path>
#
# Exit codes:
#   0 — findings registered (or no findings to register)
#   1 — caller error
#   2 — manifest is incomplete (caller should not have called this)

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REGISTER_WRITE="$(cd "$SCRIPT_DIR/.." && pwd)/register-write.sh"

die() { printf 'scanner-findings-register: %s\n' "$*" >&2; exit 1; }

STORY_KEY=""
MANIFEST_PATH=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --story)    STORY_KEY="$2"; shift 2 ;;
    --manifest) MANIFEST_PATH="$2"; shift 2 ;;
    -h|--help)
      echo "Usage: scanner-findings-register.sh --story <key> --manifest <path>"
      exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done

[ -n "$STORY_KEY" ]    || die "--story required"
[ -n "$MANIFEST_PATH" ] || die "--manifest required"
[ -f "$MANIFEST_PATH" ] || die "manifest not found: $MANIFEST_PATH"
[ -x "$REGISTER_WRITE" ] || die "register-write.sh not found: $REGISTER_WRITE"
RESOLVE_PATH="$(cd "$SCRIPT_DIR/../.." && pwd)/resolve-review-report-path.sh"

# Only process enabled, complete manifests.
enabled="$(jq -r '.enabled != false' "$MANIFEST_PATH")"
[ "$enabled" = "true" ] || exit 0

complete="$(jq -r '.complete // false' "$MANIFEST_PATH")"
if [ "$complete" != "true" ]; then
  printf 'scanner-findings-register: manifest is incomplete, skipping\n' >&2
  exit 2
fi

run_id="$(jq -r '.run_id // ""' "$MANIFEST_PATH")"
head_sha="$(jq -r '.head_sha // ""' "$MANIFEST_PATH")"
evidence_dir="$(dirname "$MANIFEST_PATH")"
older_entries="$(jq '.older_entries != false' "$MANIFEST_PATH")"

# Map scanner severity to register severity.
_map_severity() {
  case "$1" in
    critical) echo "critical" ;;
    high)     echo "high" ;;
    medium)   echo "medium" ;;
    *)        echo "low" ;;
  esac
}

added=0
present=0
pre_existing=0

# sha256 of stdin.
_sha256() {
  if command -v shasum >/dev/null 2>&1; then shasum -a 256; else sha256sum; fi | awk '{print $1}'
}

# The entries that are there already, as one JSON object: key -> text.
known='{}'
_load_known() {
  local register
  register="$("$RESOLVE_PATH" --key "$STORY_KEY" --type findings-register)" \
    || die "the path of the findings register of $STORY_KEY cannot be found"
  [ -f "$register" ] || return 0
  known="$(yq -o=json -I=0 '[.entries[] | {"key": .dedup_key, "text": .defect}]' "$register" 2>/dev/null \
    | jq -c 'map(select((.key | type) == "string" and .key != "") | {key: .key, value: .text}) | from_entries')" \
    || die "the findings register cannot be read: $register"
  [ -n "$known" ] || die "the findings register cannot be read: $register"
}
_load_known

# _is_known KEY [TEXT] — an entry with this key (and this text) is there.
_is_known() {
  printf '%s\n' "$known" | jq -e --arg k "$1" --arg t "${2-}" --argjson any "$([ "$#" -eq 1 ] && echo true || echo false)" \
    'has($k) and ($any or .[$k] == $t)' >/dev/null
}

# The findings of osv-scanner, for cross-adapter dedup: when another adapter
# reports the same advisory for the same package, that copy is skipped. An
# advisory that affects another package, or another version when both name one,
# is kept.
_osv_frag_path=/dev/null
_osv_frag="$(jq -r '[.adapters[] | select(.name == "osv-scanner" and .state == "available" and .fragment != null) | .fragment] | first // empty' "$MANIFEST_PATH" 2>/dev/null)" || _osv_frag=""
[ -z "$_osv_frag" ] || [ ! -f "$evidence_dir/$_osv_frag" ] || _osv_frag_path="$evidence_dir/$_osv_frag"

# What the register needs of a finding, one line of JSON for each. The label is
# the id, else the rule, else the message. The text names the place, unless it
# ends by naming it already, and the package with its version. A very long text
# is shortened in the middle, because Linux allows 128 KB for one argument and
# the place can stand at its end; the key is made of the whole finding, so two
# long texts stay apart.
#
# Older versions gave all findings with one id in one fragment one entry, with
# the text of the first. old_owner marks that first finding (and its equals):
# the old entry counts for it and for no other. It is read from the whole list,
# so it does not change with what is registered or left out by now. An old entry
# does not name its commit, so it counts only as long as the manifest does not
# say that the run has gone on to another one (older_entries: false).
#
# Findings that are equal in everything are numbered in number: two files can
# have names that a tool writes in the same way.
_FINDINGS_QUERY='
  def text: if type == "string" then . elif . == null then "" else tostring end;
  def line: gsub("[\\x00-\\x1f\\x7f]+"; " ");
  def old_id: .id // "unknown" | text;
  def said: del(.in_diff);
  def same_text: said | to_entries | sort_by(.key) | tojson;
  def long: length > 20000;
  def short: if long then .[0:15000] + " [... shortened, \(length) characters ...] " + .[-5000:] else . end;
  def pair: [(.package | text), (.id | text)] | tojson;
  (reduce ($osv[0].findings // [])[] as $o ({}; .[$o | pair] += [$o.version | text])) as $osv_versions |
  (reduce (.findings[] | select(.in_diff != false)) as $f ({};
     ($f | old_id) as $k | if has($k) then . else .[$k] = ($f | said) end)) as $first
  | (reduce (.findings | to_entries[] | select(.value.in_diff != false)) as $e ({seen: {}, number: {}};
     ($e.value | same_text) as $k | .seen[$k] += 1 | .number["\($e.key)"] = .seen[$k]) | .number) as $numbers
  | .findings | to_entries[] | ($numbers["\(.key)"] // 1) as $number | .value
  | (.message | text) as $msg | (.package | text) as $pkg
  | (.version | text) as $version
  | ([.path, .file | text | select(. != "")] | first // "") as $file
  | (if $file == "" then "" elif (.line | type) == "number" and .line > 0
     then "\($file):\(.line)" else $file end) as $place
  | {finding: ., number: $number, old_id: old_id,
     old_owner: ($older and $number == 1 and $first[old_id] == said and (old_id | long | not) and ($msg | long | not)),
     osv_dup: ((.id | text) as $id | $tool != "osv-scanner" and $id != "" and $id != "unknown"
               and ($osv_versions[pair] // [] | any(. == "" or $version == "" or . == $version))),
     severity: (.severity // "medium" | text), in_diff: (.in_diff != false),
     message: (if .message == null then "scanner finding" else $msg end),
     label: ([(.id | text), (.rule | text), $msg | select(. != "" and . != "unknown")]
             | (first // "unknown") | line | .[0:120])}
  | .text = (.message | short)
      + (if $place == "" or .message == $place or (.message | endswith(" at " + $place)) then "" else " at " + $place end)
      + ([if $pkg == "" then empty else "package", $pkg end, if $version == "" then empty elif $pkg == "" then "version", $version else $version end]
         | if length == 0 then "" else " [" + (join(" ") | short) + "]" end)
      + (if .number > 1 then " (number \(.number) of equal findings)" else "" end)
  | .old_id |= short | .message |= short'

# Iterate over adapters that are available and have a fragment.
adapter_count="$(jq '.adapters | length' "$MANIFEST_PATH")"
i=0
while [ "$i" -lt "$adapter_count" ]; do
  state="$(jq -r --argjson idx "$i" '.adapters[$idx].state' "$MANIFEST_PATH")"
  frag_name="$(jq -r --argjson idx "$i" '.adapters[$idx].fragment // ""' "$MANIFEST_PATH")"
  frag_sha="$(jq -r --argjson idx "$i" '.adapters[$idx].sha256 // ""' "$MANIFEST_PATH")"
  adapter_name="$(jq -r --argjson idx "$i" '.adapters[$idx].name' "$MANIFEST_PATH")"

  if [ "$state" != "available" ] || [ -z "$frag_name" ]; then
    i=$((i + 1))
    continue
  fi

  frag_path="$evidence_dir/$frag_name"
  [ -f "$frag_path" ] || { i=$((i + 1)); continue; }

  # Read findings from the fragment.
  finding_count="$(jq '.findings | length' "$frag_path" 2>/dev/null)" || finding_count=0
  [ "$finding_count" -gt 0 ] || { i=$((i + 1)); continue; }
  findings="$(jq -c --arg tool "$adapter_name" --argjson older "$older_entries" --slurpfile osv "$_osv_frag_path" "$_FINDINGS_QUERY" "$frag_path")" \
    || die "the findings of $adapter_name cannot be read: $frag_path"

  while IFS= read -r finding; do
    [ -n "$finding" ] || continue
    f_id="$(printf '%s\n' "$finding" | jq -r '.old_id')"
    f_old_owner="$(printf '%s\n' "$finding" | jq -r '.old_owner')"
    f_sev="$(printf '%s\n' "$finding" | jq -r '.severity')"
    f_msg="$(printf '%s\n' "$finding" | jq -r '.message')"
    f_text="$(printf '%s\n' "$finding" | jq -r '.text')"
    f_label="$(printf '%s\n' "$finding" | jq -r '.label')"

    # Pre-existing code: the finding is outside the story's changed lines.
    if [ "$(printf '%s\n' "$finding" | jq -r '.in_diff')" = "false" ]; then
      pre_existing=$((pre_existing + 1))
      continue
    fi

    mapped_sev="$(_map_severity "$f_sev")"

    # A copy of a finding of osv-scanner.
    if [ "$(printf '%s\n' "$finding" | jq -r '.osv_dup')" = "true" ]; then
      continue
    fi

    # The key holds run, commit and tool, and a hash of all the tool said about
    # the finding, without the mark for changed lines. Without a commit the
    # fragment stands in for it.
    f_hash="$(printf '%s\n' "$finding" | jq -cS '.finding | del(.in_diff)' | _sha256)"
    [ "${#f_hash}" -eq 64 ] || die "no sha256 of a finding (shasum or sha256sum is needed)"
    dedup="scanner:${run_id}:${head_sha:-$frag_sha}:${adapter_name}:${f_label}:${f_hash}"
    f_number="$(printf '%s\n' "$finding" | jq -r '.number')"
    [ "$f_number" -eq 1 ] || dedup="$dedup:$f_number"

    # The entry of an older version counts for its own finding only.
    if _is_known "$dedup" || { [ "$f_old_owner" = "true" ] \
         && _is_known "scanner:${run_id}:${frag_sha}:${f_id}" "$f_msg"; }; then
      present=$((present + 1))
      continue
    fi

    # Build the evidence string with the scanner source.
    evidence_text="scanner-first evidence: ${adapter_name} finding ${f_label}"
    # The lock file, also from evidence whose message does not name it.
    f_file="$(printf '%s\n' "$finding" | jq -r '.finding.lockfile // "" | tostring | gsub("[\\p{C}\\p{Zl}\\p{Zp}]"; "?")')"
    [ -z "$f_file" ] || evidence_text="$evidence_text in $f_file"

    _rw_rc=0
    "$REGISTER_WRITE" add \
      --story "$STORY_KEY" \
      --defect "$f_text" \
      --type "security" \
      --severity "$mapped_sev" \
      --gate "security-review" \
      --evidence "$evidence_text" \
      --dedup-key "$dedup" </dev/null || _rw_rc=$?
    if [ "$_rw_rc" -ne 0 ]; then
      printf 'scanner-findings-register: register-write.sh failed for %s finding %s (rc=%d)\n' "$adapter_name" "$f_label" "$_rw_rc" >&2
      exit 1
    fi

    added=$((added + 1))
    known="$(printf '%s\n' "$known" | jq -c --arg k "$dedup" --arg t "$f_text" '.[$k] = $t')"
  done <<< "$findings"

  i=$((i + 1))
done

if [ "$pre_existing" -gt 0 ]; then
  printf 'scanner-findings-register: skipped %d pre-existing finding(s) outside the story diff for %s (kept in the evidence fragment)\n' "$pre_existing" "$STORY_KEY" >&2
fi

if [ $((added + present)) -gt 0 ]; then
  printf 'scanner-findings-register: added %d finding(s) to register for %s, %d already there\n' "$added" "$STORY_KEY" "$present" >&2
fi

exit 0
