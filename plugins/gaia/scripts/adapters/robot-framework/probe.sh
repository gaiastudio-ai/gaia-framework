#!/usr/bin/env bash
# adapters/robot-framework/probe.sh — tri-state probe.
#
# Prints { "available": true|false, "version": "<semver>", "failure_kind": null|"not_installed" }.
# `robot --version` prints "Robot Framework 7.1.1 (Python ...)" and exits 251.

set -euo pipefail
LC_ALL=C
export LC_ALL

if command -v robot >/dev/null 2>&1; then
  raw="$(robot --version 2>/dev/null | head -n 1 || true)"
  ver="$(printf '%s' "$raw" | awk '{
    for (i = 1; i <= NF; i++) {
      if ($i ~ /^[0-9]+\.[0-9]+(\.[0-9]+)?/) { print $i; exit }
    }
  }')"
  ver="${ver:-unknown}"
  jq -nc --arg version "$ver" '{ available: true, version: $version, failure_kind: null }'
  exit 0
fi

jq -nc '{ available: false, version: "", failure_kind: "not_installed" }'
exit 1
