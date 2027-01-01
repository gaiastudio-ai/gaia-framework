#!/usr/bin/env bash
# record-ac-evidence.sh — record the evidence that verifies an acceptance
# criterion, and check it again later.
#
# Some criteria are checked by a record rather than by a test: a reproduction
# recorded before the change, or a CI job that ran the story's tests. This
# script writes such evidence to ac-evidence.json next to story.md. The
# coverage analyzer counts a test-to-AC map entry that names an evidence entry
# only when the entry is in the format this script writes. Never write
# ac-evidence.json by hand.
#
# Usage:
#   record-ac-evidence.sh --story-file <story.md> --ac <AC id> --kind reproduction \
#     --file <path> --command <text> --exit-code <n>
#   record-ac-evidence.sh --story-file <story.md> --ac <AC id> --kind ci-run \
#     --platform github --pull-request <n> --run-id <id> --attempt <n> \
#     --job <job name> [--repository <owner/name>]
#   record-ac-evidence.sh --story-file <story.md> --ac <AC id> --kind ci-bats-file \
#     --platform github --run-id <id> --attempt <n> --job <job name> \
#     --file <relative path> --repository <owner/name> \
#     [--pull-request <n>]
#   record-ac-evidence.sh --check-record --file <relative path> --commit <sha> \
#     --story-file <story.md>
#   record-ac-evidence.sh --verify --story-file <story.md> [--entry <id>]...
#   record-ac-evidence.sh --check-format <ac-evidence.json>
#   record-ac-evidence.sh --project-root-of <dir> | --sha256-of <file>
#     (the project and the hash as the coverage analyzer finds them)
#
# reproduction  --file is a file under the project (the nearest directory above
#               the story folder that holds a .gaia directory), given relative
#               to the project or as an absolute path. Its sha256 is recorded
#               with the command that produced it and that command's exit code.
# ci-run        the run attempt, its jobs and the pull request are read from the
#               CI platform with the gh CLI. Only github is supported. The run
#               must have the conclusion success, the named job must be in that
#               attempt with the conclusion success, the pull request must be
#               merged, and the run's head commit must be the pull request's
#               final head commit. The run's conclusion and head commit, the
#               job's conclusion, and the pull request's merged state, head
#               commit and merge commit are recorded as read. Without
#               --repository, the repository is the one gh finds for the
#               current directory.
# ci-bats-file  record an individual bats file's execution counts from a macOS
#               CI job. The job log is read to extract per-section TAP output.
#               The runner label must start with "macos". --pull-request is
#               optional (the run may be for the commit itself). Component
#               partition files (those whose section has no individual test
#               results) are refused.
#
# --check-record  read-only check: does a valid ci-bats-file record exist for
#               the given --file at the given --commit? Prints the matching
#               entry as JSON on success. Exits 1 with a reason when no
#               matching record exists, the digest does not match, or the
#               evidence file is absent. A test-ac-map.json entry must not
#               name a ci-bats-file record (they are matched by file path
#               and commit, not by evidence id).
#
# Each new entry gets the next id (ev-1, ev-2, ...), printed on success. The
# map entry then names it: {"ac": "AC1", "evidence": "ev-1"}.
#
# --verify reads every entry again (or only the given ones): the file's hash,
# or the run, its job and the pull request from the CI platform. It prints the
# recorded and the current values of each entry and whether they match.
#
# --check-format prints the first problem of an evidence file and exits 1, or
# exits 0 when the file is as this script writes it.
#
# Exit codes:
#   0 — recorded / every entry matches / the format is right
#   1 — --verify: an entry does not match or cannot be read again;
#       --check-format: the file has a problem
#   2 — nothing is recorded, or the input cannot be used; the message names
#       the cause
#
# Runs on bash 3.2 with BSD or GNU tools. Needs jq; a ci-run needs gh.

NAME="ac-evidence.json"

die() {
  printf 'record-ac-evidence.sh: %s\n' "$*" >&2
  exit 2
}

# sha256_of <file> — the file's sha256 in hex, or nothing.
sha256_of() {
  if command -v shasum > /dev/null 2>&1; then
    shasum -a 256 < "$1" | cut -d' ' -f1
  elif command -v sha256sum > /dev/null 2>&1; then
    sha256sum < "$1" | cut -d' ' -f1
  fi
}

# project_root_of <folder> — the nearest directory at or above the folder that
# holds a .gaia directory, as a physical path; nothing when there is none.
project_root_of() {
  local dir
  dir="$(cd "$1" 2> /dev/null && pwd -P)" || return 0
  while :; do
    if [ -d "$dir/.gaia" ]; then
      printf '%s' "$dir"
      return 0
    fi
    [ "$dir" != "/" ] && [ -n "$dir" ] || return 0
    dir="$(dirname "$dir")"
  done
}

# entry_digest <entry JSON> — sha256 of the entry without its digest, with
# sorted keys, so any change to a recorded value changes it.
entry_digest() {
  local out
  out="$(printf '%s' "$1" | jq -cS 'del(.digest)' 2> /dev/null)" || return 0
  if command -v shasum > /dev/null 2>&1; then
    printf '%s\n' "$out" | shasum -a 256 | cut -d' ' -f1
  elif command -v sha256sum > /dev/null 2>&1; then
    printf '%s\n' "$out" | sha256sum | cut -d' ' -f1
  fi
}

# format_problem <file> — print the first problem of an evidence file, or
# nothing when it is as this script writes it.
format_problem() {
  local file="$1" out n i entry want
  [ -f "$file" ] && [ -r "$file" ] || { printf '%s cannot be read\n' "$NAME"; return 0; }
  jq -s '.' "$file" > /dev/null 2>&1 || { printf '%s is not valid JSON\n' "$NAME"; return 0; }
  out="$(jq -r -s '
    def text: type == "string" and length > 0 and (explode | all(. >= 32 and . != 127));
    def hex($n): type == "string" and length == $n
      and (explode | all((. >= 48 and . <= 57) or (. >= 97 and . <= 102)));
    def count: type == "number" and . >= 1 and floor == .;
    def stamp: type == "string"
      and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
    def unknown($known): [keys[] | select(. as $k | $known | index($k) | not)] | .[0];
    def common: ["id", "ac", "kind", "recorded_at", "digest"];
    def rel_path: text and (startswith("/") | not) and (split("/") | all(. != "" and . != "." and . != ".."));
    def entry_problem:
      if type != "object" then "is not an object"
      elif .id | (type == "string" and test("^ev-[1-9][0-9]*$")) | not then "has no valid id"
      elif .ac | (type == "string" and test("^AC[A-Za-z0-9_-]+$")) | not then "has no valid ac"
      elif .recorded_at | stamp | not then "has no valid recorded_at"
      elif .digest | hex(64) | not then "has no valid digest"
      elif .kind == "reproduction" then
        (common + ["file", "sha256", "command", "exit_code"]) as $k
        | if unknown($k) != null then "has an unknown field " + unknown($k)
          elif .file | rel_path | not then "has no valid file"
          elif .sha256 | hex(64) | not then "has no valid sha256"
          elif .command | text | not then "has no valid command"
          elif .exit_code | (type == "number" and . >= 0 and . <= 255 and floor == .) | not
            then "has no valid exit_code"
          else null end
      elif .kind == "ci-run" then
        (common + ["platform", "repository", "pull_request", "run_id", "attempt", "job",
          "run_conclusion", "run_head_sha", "job_conclusion", "pr_merged", "pr_head_sha",
          "pr_merge_commit_sha"]) as $k
        | if unknown($k) != null then "has an unknown field " + unknown($k)
          elif .platform != "github" then "has no valid platform"
          elif .repository | (type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) | not
            then "has no valid repository"
          elif .pull_request | count | not then "has no valid pull_request"
          elif .run_id | count | not then "has no valid run_id"
          elif .attempt | count | not then "has no valid attempt"
          elif .job | text | not then "has no valid job"
          elif .run_conclusion != "success" then "has no successful run_conclusion"
          elif .job_conclusion != "success" then "has no successful job_conclusion"
          elif .pr_merged != true then "has no merged pull request (pr_merged)"
          elif .run_head_sha | hex(40) | not then "has no valid run_head_sha"
          elif .pr_head_sha | hex(40) | not then "has no valid pr_head_sha"
          elif .pr_merge_commit_sha | hex(40) | not then "has no valid pr_merge_commit_sha"
          elif .run_head_sha != .pr_head_sha
            then "has a run head commit that is not the pull request head commit"
          else null end
      elif .kind == "ci-bats-file" then
        (common + ["platform", "repository", "run_id", "attempt", "job", "file",
          "run_conclusion", "job_conclusion", "runner_label",
          "run_head_sha", "pass_count", "fail_count", "skip_count",
          "pull_request", "pr_head_sha", "pr_merge_commit_sha", "pr_merged"]) as $k
        | if unknown($k) != null then "has an unknown field " + unknown($k)
          elif .platform != "github" then "has no valid platform"
          elif .repository | (type == "string" and test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) | not
            then "has no valid repository"
          elif .run_id | count | not then "has no valid run_id"
          elif .attempt | count | not then "has no valid attempt"
          elif .job | text | not then "has no valid job"
          elif .file | rel_path | not then "has no valid file"
          elif .run_conclusion | (. == "success") | not then "has no successful run_conclusion"
          elif .job_conclusion | (. == "success") | not then "has no successful job_conclusion"
          elif .runner_label | (text and (ascii_downcase | startswith("macos"))) | not then "has no valid runner_label"
          elif .run_head_sha | hex(40) | not then "has no valid run_head_sha"
          elif .pass_count | (type == "number" and . > 0 and floor == .) | not then "has no valid pass_count"
          elif .fail_count | (type == "number" and . == 0) | not then "has no valid fail_count"
          elif .skip_count | (type == "number" and . >= 0 and floor == .) | not then "has no valid skip_count"
          elif (.pull_request // null) != null then
            if .pull_request | count | not then "has no valid pull_request"
            elif .pr_merged | (. == true) | not then "has no merged pull request (pr_merged)"
            elif .pr_head_sha | hex(40) | not then "has no valid pr_head_sha"
            elif .pr_merge_commit_sha | hex(40) | not then "has no valid pr_merge_commit_sha"
            elif .run_head_sha != .pr_head_sha
              then "has a run head commit that is not the pull request head commit"
            else null end
          else null end
      else "has no valid kind" end;
    if length != 1 or (.[0] | type) != "object" then "must hold one JSON object"
    else .[0]
      | if unknown(["schema_version", "entries"]) != null
          then "has an unknown field " + unknown(["schema_version", "entries"])
        elif .schema_version != 1 then "has no schema_version 1"
        elif (.entries | type) != "array" then "has no entries array"
        elif ([.entries[] | objects | .id] | length) != ([.entries[] | objects | .id] | unique | length)
          then "has two entries with the same id"
        else first(.entries | to_entries[] | (.key + 1) as $n
            | (.value | entry_problem) | select(. != null) | "entry \($n) \(.)") // ""
        end
    end' "$file" 2> /dev/null)" || out="could not be checked"
  if [ -n "$out" ]; then
    printf '%s %s\n' "$NAME" "$out"
    return 0
  fi
  # The digest ties every value of an entry to this script's write.
  n="$(jq '.entries | length' "$file" 2> /dev/null)" || { printf '%s could not be checked\n' "$NAME"; return 0; }
  i=0
  while [ "$i" -lt "$n" ]; do
    entry="$(jq -c --argjson i "$i" '.entries[$i]' "$file")"
    want="$(entry_digest "$entry")"
    if [ -z "$want" ] || [ "$want" != "$(printf '%s' "$entry" | jq -r '.digest')" ]; then
      printf '%s entry %d has a digest that does not match its values\n' "$NAME" "$((i + 1))"
      return 0
    fi
    i=$((i + 1))
  done
}

# gh_read <api path> <output file> — read one API path with gh; on failure the
# reason is in the output file and the status is 1.
gh_read() {
  if gh api "$1" > "$2" 2> "$2.err" && jq -e 'type == "object"' "$2" > /dev/null 2>&1; then
    return 0
  fi
  { tail -n 1 "$2.err"; } > "$2" 2> /dev/null
  [ -s "$2" ] || printf 'no answer' > "$2"
  return 1
}

# read_ci <repository> <pull request or empty> <run id> <attempt> <job> <work dir>
# Read the run attempt, the named job and optionally the pull request. Prints
# one JSON object with the values read, or a refusal on stderr with status 1.
# When <pull request> is empty, the pr_* fields are null in the output and no
# pull request is fetched.
read_ci() {
  local repo="$1" pr="$2" run="$3" attempt="$4" job="$5" work="$6"
  local base="repos/$repo" page=1 total got matches
  if ! gh_read "$base/actions/runs/$run/attempts/$attempt" "$work/run.json"; then
    printf 'the run %s attempt %s cannot be read: %s\n' "$run" "$attempt" "$(cat "$work/run.json")" >&2
    return 1
  fi
  jq -e --argjson run "$run" --argjson attempt "$attempt" \
    '.id == $run and .run_attempt == $attempt' "$work/run.json" > /dev/null 2>&1 || {
    printf 'the answer for run %s attempt %s names another run or attempt\n' "$run" "$attempt" >&2
    return 1
  }
  printf '[]\n' > "$work/jobs.json"
  while :; do
    if ! gh_read "$base/actions/runs/$run/attempts/$attempt/jobs?per_page=100&page=$page" "$work/page.json"; then
      printf 'the jobs of run %s attempt %s cannot be read: %s\n' "$run" "$attempt" "$(cat "$work/page.json")" >&2
      return 1
    fi
    jq -e '(.jobs | type) == "array" and (.total_count | type) == "number"' "$work/page.json" > /dev/null 2>&1 || {
      printf 'the jobs of run %s attempt %s cannot be read: no job list\n' "$run" "$attempt" >&2
      return 1
    }
    jq -s '.[0] + .[1].jobs' "$work/jobs.json" "$work/page.json" > "$work/jobs.next" \
      && mv -f "$work/jobs.next" "$work/jobs.json" || return 1
    total="$(jq '.total_count' "$work/page.json")"
    got="$(jq 'length' "$work/jobs.json")"
    if [ "$got" -ge "$total" ] || [ "$(jq '.jobs | length' "$work/page.json")" -eq 0 ]; then
      break
    fi
    page=$((page + 1))
  done
  matches="$(jq --arg job "$job" '[.[] | select(.name == $job)] | length' "$work/jobs.json")"
  if [ -n "$pr" ]; then
    if ! gh_read "$base/pulls/$pr" "$work/pr.json"; then
      printf 'the pull request %s cannot be read: %s\n' "$pr" "$(cat "$work/pr.json")" >&2
      return 1
    fi
  else
    printf '{"merged":null,"head":{"sha":null},"merge_commit_sha":null}\n' > "$work/pr.json"
  fi
  jq -n --slurpfile run "$work/run.json" --slurpfile pr "$work/pr.json" \
    --slurpfile jobs "$work/jobs.json" --arg job "$job" --argjson matches "$matches" '
    {run_status: $run[0].status, run_conclusion: $run[0].conclusion,
     run_head_sha: $run[0].head_sha,
     job_matches: $matches,
     job_conclusion: ([$jobs[0][] | select(.name == $job)] | if length == 1 then .[0].conclusion else null end),
     pr_merged: $pr[0].merged, pr_head_sha: $pr[0].head["sha"],
     pr_merge_commit_sha: $pr[0].merge_commit_sha}'
}

# ci_refusal <values JSON> <job> <pull request or empty> — why the values read
# cannot be recorded, or nothing. When <pull request> is empty, the PR rules
# are skipped.
ci_refusal() {
  printf '%s' "$1" | jq -r --arg job "$2" --arg pr "$3" '
    def hex40: type == "string" and test("^[0-9a-f]{40}$");
    if .run_status != "completed" or .run_conclusion != "success"
      then "the run has the conclusion \(.run_conclusion // .run_status // "unknown"), not success"
    elif .job_matches == 0 then "no job named \"\($job)\" is in the run"
    elif .job_matches > 1 then "\(.job_matches) jobs of the run are named \"\($job)\""
    elif .job_conclusion != "success"
      then "the job \"\($job)\" has the conclusion \(.job_conclusion // "none"), not success"
    elif ($pr | length) > 0 and .pr_merged != true then "the pull request \($pr) is not merged"
    elif ($pr | length) > 0 and ((.run_head_sha | hex40) and (.pr_head_sha | hex40) and (.pr_merge_commit_sha | hex40) | not)
      then "the run or the pull request has no full commit id"
    elif ($pr | length) == 0 and (.run_head_sha | hex40 | not)
      then "the run has no full commit id"
    elif ($pr | length) > 0 and .run_head_sha != .pr_head_sha
      then "the run head commit \(.run_head_sha) is not the final head commit \(.pr_head_sha) of the pull request \($pr)"
    else "" end'
}

# clean_job_log <raw> <clean> — strip BOM, CR, ANSI codes and timestamps.
# Octal \357\273\277 for the BOM (portable to macOS awk).
clean_job_log() {
  awk '
    { gsub(/\357\273\277/, ""); gsub(/\r/, ""); gsub(/\033\[[0-9;]*[A-Za-z]/, "")
      sub(/^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9]\.[0-9]*Z /, "")
      print }
  ' "$1" > "$2"
}

# fetch_job_log <repository> <job id> <out> — download the job log.
# First try without --allow-escape-sequences; retry with the flag only after
# the specific escape-sequence error message.
fetch_job_log() {
  local _fjl_repo="$1" _fjl_job_id="$2" _fjl_out="$3"
  local _fjl_path="repos/$_fjl_repo/actions/jobs/$_fjl_job_id/logs"
  if gh api "$_fjl_path" > "$_fjl_out" 2>"$_fjl_out.err"; then
    return 0
  fi
  local _fjl_err
  _fjl_err="$(cat "$_fjl_out.err" 2>/dev/null)"
  case "$_fjl_err" in
    *"escape sequences"*|*"escape-sequences"*)
      if gh api "$_fjl_path" --allow-escape-sequences > "$_fjl_out" 2>"$_fjl_out.err"; then
        return 0
      fi
      printf '%s\n' "$(cat "$_fjl_out.err" 2>/dev/null)" >&2
      return 1 ;;
  esac
  printf '%s\n' "$_fjl_err" >&2
  return 1
}

# read_bats_section <clean log> <file> — parse a single bats section.
# Prints JSON {pass_count, fail_count, skip_count} on success.
# On failure: reason on stderr, status 1.
read_bats_section() {
  local _rbs_log="$1" _rbs_file="$2"
  local _rbs_count
  _rbs_count="$(awk -v label="$_rbs_file" '
    BEGIN { count = 0; tag = "##[group]" label }
    $0 == tag { count++ }
    END { print count }
  ' "$_rbs_log")"
  if [ "${_rbs_count:-0}" -eq 0 ] 2>/dev/null; then
    printf '%s: no individual section in the job log; a file that runs inside a component partition has none\n' "$_rbs_file" >&2
    return 1
  fi
  if [ "${_rbs_count:-0}" -gt 1 ] 2>/dev/null; then
    printf '%s: duplicate section labels (%s) in the job log\n' "$_rbs_file" "$_rbs_count" >&2
    return 1
  fi
  local _rbs_tap
  _rbs_tap="$(awk -v label="$_rbs_file" '
    BEGIN { in_section = 0; tag = "##[group]" label }
    $0 == tag { in_section = 1; next }
    /##\[endgroup\]/ { if (in_section) exit }
    in_section { print }
  ' "$_rbs_log")"
  local _rbs_plan_count
  _rbs_plan_count="$(printf '%s\n' "$_rbs_tap" | grep -cE '^1\.\.[0-9]+' || true)"
  if [ "${_rbs_plan_count:-0}" -eq 0 ] 2>/dev/null; then
    printf '%s: no plan line in the section\n' "$_rbs_file" >&2
    return 1
  fi
  if [ "${_rbs_plan_count:-0}" -gt 1 ] 2>/dev/null; then
    printf '%s: %s plan lines in the section\n' "$_rbs_file" "$_rbs_plan_count" >&2
    return 1
  fi
  local _rbs_plan_total _rbs_ok _rbs_notok _rbs_skip
  _rbs_plan_total="$(printf '%s\n' "$_rbs_tap" | awk '/^1\.\.[0-9]+/ { sub(/^1\.\./, ""); print; exit }' || true)"
  [ -n "$_rbs_plan_total" ] || _rbs_plan_total=0
  _rbs_ok="$(printf '%s\n' "$_rbs_tap" | grep -cE '^ok [0-9]+' || true)"
  _rbs_notok="$(printf '%s\n' "$_rbs_tap" | grep -cE '^not ok [0-9]+' || true)"
  _rbs_skip="$(printf '%s\n' "$_rbs_tap" | grep -cE '^ok [0-9]+ .*# [sS][kK][iI][pP]' || true)"
  local _rbs_result=$((_rbs_ok + _rbs_notok))
  local _rbs_executed=$((_rbs_ok - _rbs_skip))
  if [ "$_rbs_executed" -le 0 ] 2>/dev/null; then
    printf '%s: no executed test in the section (%s ok, %s not ok, %s skipped)\n' \
      "$_rbs_file" "$_rbs_ok" "$_rbs_notok" "$_rbs_skip" >&2
    return 1
  fi
  if [ "$_rbs_notok" -gt 0 ] 2>/dev/null; then
    printf '%s: %s failed test(s) in the section\n' "$_rbs_file" "$_rbs_notok" >&2
    return 1
  fi
  if [ "$_rbs_result" -ne "$_rbs_plan_total" ] 2>/dev/null; then
    printf '%s: plan says %s but %s results found\n' "$_rbs_file" "$_rbs_plan_total" "$_rbs_result" >&2
    return 1
  fi
  local _rbs_pass=$((_rbs_ok - _rbs_skip))
  printf '{"pass_count":%d,"fail_count":%d,"skip_count":%d}\n' "$_rbs_pass" "$_rbs_notok" "$_rbs_skip"
}

# read_bats_log <repository> <job> <file> <work dir>
# Fetch and parse the job log for a bats file. Expects jobs.json to exist in
# <work dir> (written by read_ci). Extracts the runner label from the job's
# labels array, fetches the log, verifies the Operating System group holds a
# line exactly "macOS", then parses the per-file TAP section.
# Prints JSON {runner_label, pass_count, fail_count, skip_count} on success.
# On failure: reason on stderr, status 1.
read_bats_log() {
  local _rbl_repo="$1" _rbl_job="$2" _rbl_file="$3" _rbl_work="$4"
  # Runner label: find the macos-prefixed label. An absent label is not a
  # read failure here — the caller decides whether to refuse.
  local _rbl_label
  _rbl_label="$(jq -r --arg job "$_rbl_job" '
    [.[] | select(.name == $job)][0].labels
    | if type == "array" then [.[] | select(ascii_downcase | startswith("macos"))][0] // "" else "" end
  ' "$_rbl_work/jobs.json")"
  # Job ID for logs.
  local _rbl_job_id
  _rbl_job_id="$(jq --arg job "$_rbl_job" '[.[] | select(.name == $job)][0].id' "$_rbl_work/jobs.json" 2>/dev/null)"
  [ -n "$_rbl_job_id" ] && [ "$_rbl_job_id" != "null" ] || { printf 'cannot determine the job ID\n' >&2; return 1; }
  # Fetch and clean the log.
  local _rbl_raw_log="$_rbl_work/raw-job.log" _rbl_clean_log="$_rbl_work/clean-job.log"
  if ! fetch_job_log "$_rbl_repo" "$_rbl_job_id" "$_rbl_raw_log" 2>"$_rbl_work/fetch.err"; then
    printf 'failed to fetch the job log: %s\n' "$(cat "$_rbl_work/fetch.err" 2>/dev/null)" >&2
    return 1
  fi
  clean_job_log "$_rbl_raw_log" "$_rbl_clean_log"
  # Check the Operating System group for a line exactly "macOS".
  local _rbl_os_ok
  _rbl_os_ok="$(awk '
    BEGIN { in_os = 0; found = 0 }
    $0 == "##[group]Operating System" { in_os = 1; next }
    /##\[endgroup\]/ { in_os = 0; next }
    in_os { if ($0 == "macOS") found = 1 }
    END { print found }
  ' "$_rbl_clean_log")"
  if [ "$_rbl_os_ok" != "1" ]; then
    printf 'the Operating System group does not contain macOS\n' >&2
    return 1
  fi
  # Parse the section.
  local _rbl_counts
  _rbl_counts="$(read_bats_section "$_rbl_clean_log" "$_rbl_file")" || return 1
  # Build result JSON.
  local _rbl_pass _rbl_fail _rbl_skip
  _rbl_pass="$(printf '%s' "$_rbl_counts" | jq -r '.pass_count')"
  _rbl_fail="$(printf '%s' "$_rbl_counts" | jq -r '.fail_count')"
  _rbl_skip="$(printf '%s' "$_rbl_counts" | jq -r '.skip_count')"
  jq -n --arg label "$_rbl_label" --argjson pass "$_rbl_pass" --argjson fail "$_rbl_fail" \
    --argjson skip "$_rbl_skip" \
    '{runner_label:$label, pass_count:$pass, fail_count:$fail, skip_count:$skip}'
}

# read_bats_run <repository> <pr or empty> <run> <attempt> <job> <file> <work dir>
# Full reader for a ci-bats-file run. Uses read_ci + read_bats_log.
# Prints one JSON object with ALL recorded values, or a reason on stderr
# with status 1.
read_bats_run() {
  local _rbr_repo="$1" _rbr_pr="$2" _rbr_run="$3" _rbr_attempt="$4"
  local _rbr_job="$5" _rbr_file="$6" _rbr_work="$7"
  local _rbr_values
  _rbr_values="$(read_ci "$_rbr_repo" "$_rbr_pr" "$_rbr_run" "$_rbr_attempt" "$_rbr_job" "$_rbr_work" 2>&1)" || {
    printf '%s\n' "$_rbr_values" >&2
    return 1
  }
  # Job must exist: a gone job means CANNOT BE READ.
  local _rbr_jmatches
  _rbr_jmatches="$(printf '%s' "$_rbr_values" | jq -r '.job_matches')"
  if [ "${_rbr_jmatches:-0}" -eq 0 ] 2>/dev/null; then
    printf 'no job named "%s" is in the run\n' "$_rbr_job" >&2
    return 1
  fi
  local _rbr_log_result
  _rbr_log_result="$(read_bats_log "$_rbr_repo" "$_rbr_job" "$_rbr_file" "$_rbr_work" 2>&1)" || {
    printf '%s\n' "$_rbr_log_result" >&2
    return 1
  }
  # Build result JSON from read_ci values + read_bats_log counts.
  local _rbr_rc _rbr_jc _rbr_head
  _rbr_rc="$(printf '%s' "$_rbr_values" | jq -r '.run_conclusion // "unknown"')"
  _rbr_jc="$(printf '%s' "$_rbr_values" | jq -r '.job_conclusion // "unknown"')"
  _rbr_head="$(printf '%s' "$_rbr_values" | jq -r '.run_head_sha // ""')"
  local _rbr_label _rbr_pass _rbr_fail _rbr_skip
  _rbr_label="$(printf '%s' "$_rbr_log_result" | jq -r '.runner_label')"
  _rbr_pass="$(printf '%s' "$_rbr_log_result" | jq -r '.pass_count')"
  _rbr_fail="$(printf '%s' "$_rbr_log_result" | jq -r '.fail_count')"
  _rbr_skip="$(printf '%s' "$_rbr_log_result" | jq -r '.skip_count')"
  local _rbr_out
  _rbr_out="$(jq -n --arg rc "$_rbr_rc" --arg jc "$_rbr_jc" --arg head "$_rbr_head" \
    --arg label "$_rbr_label" --argjson pass "$_rbr_pass" --argjson fail "$_rbr_fail" \
    --argjson skip "$_rbr_skip" \
    '{run_conclusion:$rc, run_head_sha:$head, job_conclusion:$jc, runner_label:$label,
      pass_count:$pass, fail_count:$fail, skip_count:$skip}')"
  if [ -n "$_rbr_pr" ]; then
    local _rbr_pr_head _rbr_pr_merge _rbr_pr_merged
    _rbr_pr_head="$(printf '%s' "$_rbr_values" | jq -r '.pr_head_sha // ""')"
    _rbr_pr_merge="$(printf '%s' "$_rbr_values" | jq -r '.pr_merge_commit_sha // ""')"
    _rbr_pr_merged="$(printf '%s' "$_rbr_values" | jq -r '.pr_merged // false')"
    _rbr_out="$(printf '%s' "$_rbr_out" | jq --arg ph "$_rbr_pr_head" --arg pm "$_rbr_pr_merge" \
      --argjson merged "$_rbr_pr_merged" \
      '. + {pr_head_sha:$ph, pr_merge_commit_sha:$pm, pr_merged:$merged}')"
  fi
  printf '%s\n' "$_rbr_out"
}

# story_has_ac <story file> <AC id> — the story lists that criterion.
story_has_ac() {
  grep -Eq "^- \[[ xX]\] \*\*$2([^A-Za-z0-9_-]|\$)" "$1"
}

# next_id <evidence file> — the id for a new entry.
next_id() {
  if [ -f "$1" ]; then
    jq -r '[.entries[].id | ltrimstr("ev-") | tonumber] | (max // 0) + 1 | "ev-\(.)"' "$1"
  else
    printf 'ev-1\n'
  fi
}

# positive <value> — a whole number above zero without a leading zero.
positive() {
  case "$1" in
    ''|0*|*[!0123456789]*) return 1 ;;
  esac
  [ "${#1}" -le 15 ]
}

# verify_entry <entry JSON> <project root> <work dir> — print the recorded and
# current values of one entry; status 1 on a mismatch or a failed read.
verify_entry() {
  local entry="$1" root="$2" work="$3" id kind ac file now rec current fields
  id="$(printf '%s' "$entry" | jq -r '.id')"
  kind="$(printf '%s' "$entry" | jq -r '.kind')"
  ac="$(printf '%s' "$entry" | jq -r '.ac')"
  if [ "$kind" = "reproduction" ]; then
    file="$(printf '%s' "$entry" | jq -r '.file')"
    rec="$(printf '%s' "$entry" | jq -r '.sha256')"
    now=""
    [ ! -f "$root/$file" ] || [ -L "$root/$file" ] || now="$(sha256_of "$root/$file")"
    if [ -z "$now" ]; then
      printf 'entry %s (reproduction, %s): file %s, recorded sha256 %s, now: cannot be read: CANNOT BE READ\n' \
        "$id" "$ac" "$file" "$rec"
      return 1
    fi
    if [ "$now" = "$rec" ]; then
      printf 'entry %s (reproduction, %s): file %s, recorded sha256 %s, now %s: match\n' "$id" "$ac" "$file" "$rec" "$now"
      return 0
    fi
    printf 'entry %s (reproduction, %s): file %s, recorded sha256 %s, now %s: MISMATCH\n' "$id" "$ac" "$file" "$rec" "$now"
    return 1
  fi
  if [ "$kind" = "ci-bats-file" ]; then
    # Verify the digest first; a tampered entry is refused before any CI call.
    local cr_digest cr_want cr_file cr_repo cr_run cr_attempt cr_job
    cr_digest="$(printf '%s' "$entry" | jq -r '.digest')"
    cr_want="$(entry_digest "$entry")"
    if [ -z "$cr_want" ] || [ "$cr_want" != "$cr_digest" ]; then
      printf 'entry %s (ci-bats-file, %s): file %s, digest MISMATCH\n' "$id" "$ac" \
        "$(printf '%s' "$entry" | jq -r '.file')"
      return 1
    fi
    cr_file="$(printf '%s' "$entry" | jq -r '.file')"
    cr_repo="$(printf '%s' "$entry" | jq -r '.repository')"
    cr_run="$(printf '%s' "$entry" | jq -r '.run_id')"
    cr_attempt="$(printf '%s' "$entry" | jq -r '.attempt')"
    cr_job="$(printf '%s' "$entry" | jq -r '.job')"
    local cr_pr=""
    cr_pr="$(printf '%s' "$entry" | jq -r '.pull_request // empty')" || cr_pr=""
    # Re-read ALL values via read_bats_run (the shared reader).
    local cr_now
    cr_now="$(read_bats_run "$cr_repo" "$cr_pr" "$cr_run" "$cr_attempt" "$cr_job" "$cr_file" "$work" 2>"$work/read.err")" || {
      printf 'entry %s (ci-bats-file, %s): file %s, run %s: %s: CANNOT BE READ\n' \
        "$id" "$ac" "$cr_file" "$cr_run" "$(head -n 1 "$work/read.err")"
      return 1
    }
    # Compare every recorded field.
    local cr_mismatch="" cr_fields
    cr_fields="run_conclusion run_head_sha job_conclusion runner_label pass_count fail_count skip_count"
    if [ -n "$cr_pr" ]; then
      cr_fields="$cr_fields pr_head_sha pr_merge_commit_sha pr_merged"
    fi
    local cr_f cr_rec cr_cur
    for cr_f in $cr_fields; do
      cr_rec="$(printf '%s' "$entry" | jq -r --arg f "$cr_f" '.[$f] // ""')"
      cr_cur="$(printf '%s' "$cr_now" | jq -r --arg f "$cr_f" '.[$f] // ""')"
      if [ "$cr_rec" != "$cr_cur" ]; then
        cr_mismatch="${cr_mismatch:+$cr_mismatch; }$cr_f recorded $cr_rec, now $cr_cur"
      fi
    done
    if [ -n "$cr_mismatch" ]; then
      printf 'entry %s (ci-bats-file, %s): file %s, run %s: %s: MISMATCH\n' \
        "$id" "$ac" "$cr_file" "$cr_run" "$cr_mismatch"
      return 1
    fi
    printf 'entry %s (ci-bats-file, %s): file %s, run %s: match\n' "$id" "$ac" "$cr_file" "$cr_run"
    return 0
  fi
  if ! current="$(read_ci "$(printf '%s' "$entry" | jq -r '.repository')" \
      "$(printf '%s' "$entry" | jq -r '.pull_request')" "$(printf '%s' "$entry" | jq -r '.run_id')" \
      "$(printf '%s' "$entry" | jq -r '.attempt')" "$(printf '%s' "$entry" | jq -r '.job')" \
      "$work" 2> "$work/read.err")"; then
    printf 'entry %s (ci-run, %s): run %s attempt %s, pull request %s: %s: CANNOT BE READ\n' "$id" "$ac" \
      "$(printf '%s' "$entry" | jq -r '.run_id')" "$(printf '%s' "$entry" | jq -r '.attempt')" \
      "$(printf '%s' "$entry" | jq -r '.pull_request')" "$(head -n 1 "$work/read.err")"
    return 1
  fi
  fields="run_conclusion run_head_sha job_conclusion pr_merged pr_head_sha pr_merge_commit_sha"
  printf '%s' "$entry" | jq -r --argjson now "$current" --arg fields "$fields" '
    . as $rec
    | [($fields | split(" "))[] | . as $f
       | {f: $f, rec: ($rec[$f] | tostring), now: ($now[$f] | tostring)}] as $rows
    | "entry \($rec.id) (ci-run, \($rec.ac)): run \($rec.run_id) attempt \($rec.attempt), job \"\($rec.job)\", pull request \($rec.pull_request): "
      + ([$rows[] | "\(.f) recorded \(.rec), now \(.now)"] | join("; "))
      + (if all($rows[]; .rec == .now) then ": match" else ": MISMATCH" end)' > "$work/line"
  cat "$work/line"
  case "$(cat "$work/line")" in
    *": match") return 0 ;;
  esac
  return 1
}

main() {
  set -euo pipefail
  LC_ALL=C
  export LC_ALL

  # The coverage analyzer finds the project and hashes a file the same way.
  case "${1:-}" in
    --project-root-of|--sha256-of)
      [ "$#" -eq 2 ] || die "$1 takes one path"
      local value
      if [ "$1" = "--project-root-of" ]; then
        value="$(project_root_of "$2")"
      else
        [ -f "$2" ] && [ ! -L "$2" ] || die "not a regular file: $2"
        value="$(sha256_of "$2")"
      fi
      [ -n "$value" ] || exit 1
      printf '%s\n' "$value"
      exit 0 ;;
  esac

  if [ "${1:-}" = "--check-format" ]; then
    [ "$#" -eq 2 ] || die "--check-format takes one file"
    command -v jq > /dev/null 2>&1 || die "jq is required"
    local problem
    problem="$(format_problem "$2")"
    [ -n "$problem" ] || exit 0
    printf '%s\n' "$problem"
    exit 1
  fi

  local verify=0 check_record=0 story="" ac="" kind="" file="" cmd="" cmd_set=0 code="" platform="" pr="" run=""
  local attempt="" job="" repository="" entries="" commit_arg=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --verify) verify=1; shift ;;
      --check-record) check_record=1; shift ;;
      --story-file|--ac|--kind|--file|--exit-code|--platform|--pull-request|--run-id|--attempt|--job|--repository|--entry|--commit)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"
        case "$1" in
          --story-file) story="$2" ;;
          --ac) ac="$2" ;;
          --kind) kind="$2" ;;
          --file) file="$2" ;;
          --exit-code) code="$2" ;;
          --platform) platform="$2" ;;
          --pull-request) pr="$2" ;;
          --run-id) run="$2" ;;
          --attempt) attempt="$2" ;;
          --job) job="$2" ;;
          --repository) repository="$2" ;;
          --entry) entries="$entries $2" ;;
          --commit) commit_arg="$2" ;;
        esac
        shift 2 ;;
      --command)
        [ "$#" -ge 2 ] && [ -n "$2" ] || die "$1 needs a value"
        cmd="$2"; cmd_set=1; shift 2 ;;
      *) die "unknown argument: $1" ;;
    esac
  done

  command -v jq > /dev/null 2>&1 || die "jq is required"
  [ -n "$story" ] || die "missing required --story-file"
  [ "${story##*/}" = "story.md" ] || die "the story file must be named story.md: $story"
  [ -f "$story" ] || die "story file not found: $story"
  local folder root record work problem
  folder="$(cd "$(dirname "$story")" && pwd -P)" || die "cannot open the story folder of $story"
  record="$folder/$NAME"
  root="$(project_root_of "$folder")"
  [ -n "$root" ] || die "no project above the story folder: no directory above $folder holds a .gaia directory"

  if [ -e "$record" ] || [ -L "$record" ]; then
    problem="$(format_problem "$record")"
    [ -z "$problem" ] || die "$problem; it is left as it is"
  fi

  work="$(mktemp -d "${TMPDIR:-/tmp}/ac-evidence-XXXXXX")" || die "cannot create a temporary directory"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'" EXIT

  if [ "$verify" -eq 1 ]; then
    [ -f "$record" ] || die "$NAME is missing in $folder"
    local n i entry id bad=0 seen=0
    if [ -n "$entries" ]; then
      for id in $entries; do
        jq -e --arg id "$id" 'any(.entries[]; .id == $id)' "$record" > /dev/null \
          || die "no entry $id in $NAME"
      done
    fi
    command -v gh > /dev/null 2>&1 || ! jq -e 'any(.entries[]; .kind == "ci-run" or .kind == "ci-bats-file")' "$record" > /dev/null \
      || die "gh is required to read a CI run again"
    n="$(jq '.entries | length' "$record")"
    i=0
    while [ "$i" -lt "$n" ]; do
      entry="$(jq -c --argjson i "$i" '.entries[$i]' "$record")"
      id="$(printf '%s' "$entry" | jq -r '.id')"
      i=$((i + 1))
      case " $entries " in
        "  ") ;;
        *" $id "*) ;;
        *) continue ;;
      esac
      seen=$((seen + 1))
      verify_entry "$entry" "$root" "$work" || bad=1
    done
    [ "$seen" -gt 0 ] || die "$NAME has no entries"
    exit "$bad"
  fi

  # --check-record: read-only check whether a ci-bats-file record counts for
  # a file and commit. Prints one JSON line on success; exits 1 on no match.
  if [ "$check_record" -eq 1 ]; then
    [ -n "$file" ] || die "--check-record requires --file"
    [ -n "$commit_arg" ] || die "--check-record requires --commit"
    [ -f "$record" ] || { printf 'no record\n' >&2; exit 1; }
    local problem_cr
    problem_cr="$(format_problem "$record")"
    [ -z "$problem_cr" ] || { printf 'format: %s\n' "$problem_cr" >&2; exit 1; }
    # Find matching ci-bats-file entries.
    local match
    match="$(jq -c --arg file "$file" --arg commit "$commit_arg" '
      [.entries[]
       | select(.kind == "ci-bats-file")
       | select(.file == $file)
       | select(
           (.pr_merge_commit_sha // "") == $commit
           or .run_head_sha == $commit
         )
       | select(.pass_count + .fail_count > 0)
       | select(.fail_count == 0)
      ] | if length > 0 then .[0] else empty end
    ' "$record" 2>/dev/null)" || match=""
    if [ -z "$match" ]; then
      printf 'no matching record for %s at %s\n' "$file" "$commit_arg" >&2
      exit 1
    fi
    # Verify digest.
    local cr_digest cr_want
    cr_digest="$(printf '%s' "$match" | jq -r '.digest')"
    cr_want="$(entry_digest "$match")"
    if [ -z "$cr_want" ] || [ "$cr_want" != "$cr_digest" ]; then
      printf 'digest mismatch for %s\n' "$file" >&2
      exit 1
    fi
    printf '%s\n' "$match"
    exit 0
  fi

  [ -n "$ac" ] || die "missing required --ac"
  case "$ac" in
    AC[A-Za-z0-9_-]*) case "${ac#AC}" in ''|*[!A-Za-z0-9_-]*) die "not an AC id: $ac" ;; esac ;;
    *) die "not an AC id: $ac" ;;
  esac
  story_has_ac "$story" "$ac" || die "the story has no criterion $ac"
  [ -n "$kind" ] || die "missing required --kind (reproduction or ci-run)"

  local new
  case "$kind" in
    reproduction)
      [ -z "$platform$pr$run$attempt$job$repository" ] || die "a reproduction takes --file, --command and --exit-code only"
      [ -n "$file" ] || die "missing required --file"
      [ "$cmd_set" -eq 1 ] || die "missing required --command"
      [ -n "$code" ] || die "missing required --exit-code"
      case "$code" in
        ''|*[!0123456789]*) die "--exit-code must be a number from 0 to 255: $code" ;;
      esac
      [ "${#code}" -le 3 ] && [ "$code" -le 255 ] || die "--exit-code must be a number from 0 to 255: $code"
      case "$cmd" in
        *[[:cntrl:]]*) die "the command must be one line of text" ;;
      esac
      local path dir rel hash
      case "$file" in
        /*) path="$file" ;;
        *) path="$root/$file" ;;
      esac
      [ ! -L "$path" ] || die "the file is a symbolic link: $file"
      [ -f "$path" ] || die "the file does not exist: $file"
      dir="$(cd "$(dirname "$path")" 2> /dev/null && pwd -P)" || die "the file does not exist: $file"
      case "$dir/" in
        "$root"/*) rel="${dir#"$root"}/${path##*/}"; rel="${rel#/}" ;;
        *) die "the file is not under the project $root: $file" ;;
      esac
      case "$rel" in
        *[[:cntrl:]]*) die "the file name has a control character: $file" ;;
      esac
      hash="$(sha256_of "$root/$rel")"
      [ -n "$hash" ] || die "no sha256 tool available (need shasum or sha256sum)"
      new="$(jq -n --arg ac "$ac" --arg file "$rel" --arg hash "$hash" --arg cmd "$cmd" \
        --argjson code "$((10#$code))" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{ac: $ac, kind: "reproduction", file: $file, sha256: $hash, command: $cmd,
          exit_code: $code, recorded_at: $at}')"
      ;;
    ci-run)
      [ -z "$file$code" ] && [ "$cmd_set" -eq 0 ] || die "a ci-run takes no --file, --command or --exit-code"
      [ -n "$platform" ] || die "missing required --platform"
      [ "$platform" = "github" ] || die "the CI platform $platform cannot be read: only github is supported"
      positive "$pr" || die "--pull-request must be a whole number above zero: ${pr:-missing}"
      positive "$run" || die "--run-id must be a whole number above zero: ${run:-missing}"
      positive "$attempt" || die "--attempt must be a whole number above zero: ${attempt:-missing}"
      [ -n "$job" ] || die "missing required --job"
      case "$job" in
        *[[:cntrl:]]*) die "the job name must be one line of text" ;;
      esac
      command -v gh > /dev/null 2>&1 || die "gh is required to read a CI run"
      if [ -z "$repository" ]; then
        repository="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2> /dev/null)" \
          || die "the repository cannot be read with gh; give --repository"
      fi
      printf '%s' "$repository" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
        || die "--repository must be owner/name: $repository"
      local values refusal
      values="$(read_ci "$repository" "$pr" "$run" "$attempt" "$job" "$work" 2> "$work/read.err")" \
        || die "$(head -n 1 "$work/read.err"); nothing is recorded"
      refusal="$(ci_refusal "$values" "$job" "$pr")"
      [ -z "$refusal" ] || die "$refusal; nothing is recorded"
      new="$(printf '%s' "$values" | jq --arg ac "$ac" --arg repo "$repository" --argjson pr "$pr" \
        --argjson run "$run" --argjson attempt "$attempt" --arg job "$job" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
        {ac: $ac, kind: "ci-run", platform: "github", repository: $repo, pull_request: $pr,
         run_id: $run, attempt: $attempt, job: $job, run_conclusion: .run_conclusion,
         run_head_sha: .run_head_sha, job_conclusion: .job_conclusion, pr_merged: .pr_merged,
         pr_head_sha: .pr_head_sha, pr_merge_commit_sha: .pr_merge_commit_sha, recorded_at: $at}')"
      ;;
    ci-bats-file)
      [ -z "$code" ] && [ "$cmd_set" -eq 0 ] || die "a ci-bats-file takes no --command or --exit-code"
      [ -n "$file" ] || die "missing required --file (repository-relative bats path)"
      [ -n "$platform" ] || die "missing required --platform"
      [ "$platform" = "github" ] || die "the CI platform $platform cannot be read: only github is supported"
      positive "$run" || die "--run-id must be a whole number above zero: ${run:-missing}"
      positive "$attempt" || die "--attempt must be a whole number above zero: ${attempt:-missing}"
      [ -n "$job" ] || die "missing required --job"
      command -v gh > /dev/null 2>&1 || die "gh is required to read a CI run"
      if [ -z "$repository" ]; then
        repository="$(gh repo view --json nameWithOwner --jq .nameWithOwner 2> /dev/null)" \
          || die "the repository cannot be read with gh; give --repository"
      fi
      printf '%s' "$repository" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
        || die "--repository must be owner/name: $repository"
      # Read CI data via the shared reader.
      # --pull-request is optional for ci-bats-file.
      local values refusal
      if [ -n "$pr" ]; then
        positive "$pr" || die "--pull-request must be a whole number above zero: $pr"
      fi
      values="$(read_ci "$repository" "${pr:-}" "$run" "$attempt" "$job" "$work" 2> "$work/read.err")" \
        || die "$(head -n 1 "$work/read.err"); nothing is recorded"
      refusal="$(ci_refusal "$values" "$job" "${pr:-}")"
      [ -z "$refusal" ] || die "$refusal; nothing is recorded"
      # Read the job log via the shared reader.
      local log_result
      log_result="$(read_bats_log "$repository" "$job" "$file" "$work" 2>"$work/log.err")" \
        || die "$(cat "$work/log.err"); nothing is recorded"
      # Recording requires a macOS runner label.
      local runner_label
      runner_label="$(printf '%s' "$log_result" | jq -r '.runner_label')"
      [ -n "$runner_label" ] \
        || die "the job \"$job\" does not have a macos label; nothing is recorded"
      # Build the entry from shared reader output.
      local run_head_sha run_conclusion job_conclusion
      run_head_sha="$(printf '%s' "$values" | jq -r '.run_head_sha // ""')"
      run_conclusion="$(printf '%s' "$values" | jq -r '.run_conclusion // "unknown"')"
      job_conclusion="$(printf '%s' "$values" | jq -r '.job_conclusion // "unknown"')"
      local pass_count fail_count skip_count
      pass_count="$(printf '%s' "$log_result" | jq -r '.pass_count')"
      fail_count="$(printf '%s' "$log_result" | jq -r '.fail_count')"
      skip_count="$(printf '%s' "$log_result" | jq -r '.skip_count')"
      new="$(jq -n --arg ac "$ac" --arg repo "$repository" --arg job "$job" \
        --arg file "$file" --arg platform "github" \
        --argjson run "$run" --argjson attempt "$attempt" \
        --arg run_head_sha "$run_head_sha" \
        --arg run_conclusion "$run_conclusion" \
        --arg job_conclusion "$job_conclusion" \
        --arg runner_label "$runner_label" \
        --argjson pass "$pass_count" --argjson fail "$fail_count" --argjson skip "$skip_count" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{ac: $ac, kind: "ci-bats-file", platform: $platform, repository: $repo,
         run_id: $run, attempt: $attempt, job: $job, file: $file,
         run_conclusion: $run_conclusion, job_conclusion: $job_conclusion,
         runner_label: $runner_label, run_head_sha: $run_head_sha,
         pass_count: $pass, fail_count: $fail, skip_count: $skip,
         recorded_at: $at}')"
      # Add PR fields when present.
      if [ -n "$pr" ]; then
        local pr_head_sha pr_merge_commit_sha pr_merged
        pr_head_sha="$(printf '%s' "$values" | jq -r '.pr_head_sha // ""')"
        pr_merge_commit_sha="$(printf '%s' "$values" | jq -r '.pr_merge_commit_sha // ""')"
        pr_merged="$(printf '%s' "$values" | jq -r '.pr_merged // false')"
        new="$(printf '%s' "$new" | jq --argjson pr "$pr" --arg pr_head "$pr_head_sha" \
          --arg pr_merge "$pr_merge_commit_sha" --argjson merged "$pr_merged" \
          '. + {pull_request: $pr, pr_head_sha: $pr_head, pr_merge_commit_sha: $pr_merge, pr_merged: $merged}')"
      fi
      ;;
    *) die "--kind must be reproduction, ci-run or ci-bats-file: $kind" ;;
  esac

  local id digest tmp
  id="$(next_id "$record")" || die "cannot read $record"
  new="$(printf '%s' "$new" | jq -c --arg id "$id" '{id: $id} + .')"
  digest="$(entry_digest "$new")"
  [ -n "$digest" ] || die "no sha256 tool available (need shasum or sha256sum)"
  new="$(printf '%s' "$new" | jq -c --arg d "$digest" '. + {digest: $d}')"
  if [ -f "$record" ]; then
    cat "$record" > "$work/old" || die "cannot read $record"
  else
    printf '{"schema_version":1,"entries":[]}\n' > "$work/old"
  fi
  tmp="$folder/.$NAME.$$.tmp"
  # shellcheck disable=SC2064
  trap "rm -rf '$work'; rm -f '$tmp'" EXIT
  jq --argjson new "$new" '.entries += [$new]' "$work/old" > "$tmp" || die "cannot write $record"
  problem="$(format_problem "$tmp")"
  [ -z "$problem" ] || die "$problem; nothing is recorded"
  mv -f "$tmp" "$record" || die "cannot write $record"
  printf 'record-ac-evidence.sh: %s recorded for %s in %s\n' "$id" "$ac" "$record"
  printf '%s\n' "$id"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
