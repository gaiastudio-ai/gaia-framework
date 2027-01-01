#!/usr/bin/env bash
# macos-bash32-result.sh — decide the result of the required check
# `macos-bash32` from the results of the jobs that do the work.
#
# Usage: macos-bash32-result.sh <classify-result> <change-type> <part>=<result>...
#
# Successful (exit 0) in exactly two cases:
#   1. every part succeeded
#   2. the change classification succeeded and said docs-only, and every part
#      was skipped because of that
# Everything else fails (exit 1): a part that failed, was cancelled or was
# skipped for another reason, an empty or unknown result, no parts at all, or
# a classification that did not succeed.

set -euo pipefail

if [ "$#" -lt 3 ]; then
  echo "::error::macos-bash32: expected a classification result, a change type and at least one part"
  exit 1
fi
classify="$1"
change_type="$2"
shift 2

all_success=1
all_skipped=1
echo "diff-classify: ${classify:-<empty>}, change type: ${change_type:-<empty>}"
for part in "$@"; do
  result="${part#*=}"
  [ "$result" != "$part" ] || result=""
  echo "${part%%=*}: ${result:-<empty>}"
  [ "$result" = "success" ] || all_success=0
  [ "$result" = "skipped" ] || all_skipped=0
done

if [ "$all_success" -eq 1 ] && [ "$classify" = "success" ]; then
  echo "macos-bash32: all parts succeeded."
  exit 0
fi
if [ "$all_skipped" -eq 1 ] && [ "$classify" = "success" ] && [ "$change_type" = "docs-only" ]; then
  echo "macos-bash32: docs-only change, the macOS tests are not needed."
  exit 0
fi
echo "::error::macos-bash32: not every macOS bash 3.2 part succeeded"
exit 1
