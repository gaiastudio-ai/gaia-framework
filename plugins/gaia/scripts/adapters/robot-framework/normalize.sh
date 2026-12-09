#!/usr/bin/env bash
# adapters/robot-framework/normalize.sh — project the run.sh fragment (stdin)
# to the canonical findings array [ { rule, severity, file, line, message } ].

set -euo pipefail
LC_ALL=C
export LC_ALL

command -v jq >/dev/null 2>&1 || { echo "normalize.sh: jq is required but not on PATH" >&2; exit 1; }

input="$(cat)"
if [ -z "$input" ]; then
  printf '%s\n' '[]'
  exit 0
fi

printf '%s' "$input" | jq -c '
  (.findings // [])
  | map({
      rule: (.rule // ""),
      severity: (.severity // "info"),
      file: (.file // ""),
      line: (.line // 0),
      message: (.message // "")
    })
'
