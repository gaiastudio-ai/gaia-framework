#!/usr/bin/env bash
# flakiness-analyzer.sh — GAIA review-common Phase 3A flakiness detector.
#
# Purpose
# -------
# Static-source flakiness signal source. Detects three
# patterns that strongly correlate with flaky tests:
#
#   - retry-heuristic           : `.retry(`, `retries:`, `flaky:`, `@RepeatedTest`,
#                                 `@Retry`, `pytest.mark.flaky`
#   - time-dependent-assertion  : `Date.now()`, `setTimeout(`, `sleep(`,
#                                 `time.sleep(`, `Thread.sleep(`,
#                                 `System.currentTimeMillis()` within 5 lines
#                                 of an expect/assert/should call
#   - shared-state-mutation     : write to a module-level/global variable inside
#                                 `beforeAll` / `beforeEach` / `setUp` / `setUpClass`
#                                 with no matching `afterAll`/`afterEach`/
#                                 `tearDown` reset
#
# Output (stdout): a JSON fragment of the canonical Phase 3A check shape:
#
#   {
#     "name": "flakiness-analyzer",
#     "scope": "file",
#     "status": "passed|failed|errored",
#     "error_reason": "<only when errored: the rule or file that is not done>",
#     "findings": [
#       {"file":"<path>","line":<int>,"severity":"warning",
#        "rule":"<retry-heuristic|time-dependent-assertion|shared-state-mutation|
#                 not-scanned>",
#        "message":"<text>","blocking":false,"category":"flakiness"}
#     ]
#   }
#
# Status `failed` whenever ≥1 finding is emitted, exit 0. When a rule could not
# run or a test file could not be read to its end, the status is `errored`, the
# findings of the other rules are kept, and the exit code is 2. Caller error:
# exit 1. A path that does not exist is named by a finding `not-scanned`: the
# file list of a change also names the files it deletes.
#
# Invocation
# ----------
#   flakiness-analyzer.sh <path>...
#   flakiness-analyzer.sh --file-list <listfile>
#   flakiness-analyzer.sh --help
#
# POSIX discipline: bash + set -euo pipefail + LC_ALL=C; macOS bash 3.2 + BSD
# awk compatible (no 3-arg match, no associative arrays); no jq dependency.
# The awk programs have no interval expressions: mawk, the default awk of Debian
# and Ubuntu, stops at some of them and matches others too short.

set -euo pipefail
LC_ALL=C
export LC_ALL

SCRIPT_NAME="flakiness-analyzer.sh"

die() { printf '%s: %s\n' "$SCRIPT_NAME" "$*" >&2; exit 1; }

usage() {
  cat <<EOF
$SCRIPT_NAME — Phase 3A flakiness analyzer.

Usage:
  $SCRIPT_NAME <path>...
  $SCRIPT_NAME --file-list <listfile>
  $SCRIPT_NAME --help

Detects retry heuristics, time-dependent assertions, shared-state mutations.
Emits a single analysis-results.json checks[] fragment to stdout.
Exit 0 on a complete scan, exit 2 with status errored when a rule could not run.
EOF
}

# ---------- arg parsing ----------

PATHS=()
FILE_LIST=""
while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --file-list)
      [ $# -ge 2 ] || die "--file-list requires a path"
      FILE_LIST="$2"; shift 2 ;;
    --) shift; while [ $# -gt 0 ]; do PATHS+=("$1"); shift; done ;;
    -*) die "unknown flag: $1" ;;
    *) PATHS+=("$1"); shift ;;
  esac
done

[ -n "$FILE_LIST" ] || [ "${#PATHS[@]}" -gt 0 ] || die "no path given"
if [ -n "$FILE_LIST" ] && [ ! -f "$FILE_LIST" ]; then
  die "file list not found: $FILE_LIST"
fi

# shellcheck source=../lib/detector-steps.sh
. "$(cd "$(dirname "$0")" && pwd)/../lib/detector-steps.sh"
detector_begin flakiness-analyzer flakiness warning

# ---------- discover input files ----------

# shellcheck disable=SC2034  # read by the shared frame
DETECTOR_NAMES=('*.test.ts' '*.test.tsx' '*.test.js' '*.test.jsx'
  '*.spec.ts' '*.spec.tsx' '*.spec.js' '*.spec.jsx'
  'test_*.py' '*_test.py' '*Test.java' '*Tests.java' '*_test.go')
# The file list of a change also names the files it deletes.
# shellcheck disable=SC2034  # read by the shared frame
DETECTOR_GONE=note

[ -z "$FILE_LIST" ] || detector_add_list "$FILE_LIST"
for p in ${PATHS[@]+"${PATHS[@]}"}; do
  detector_add_path "$p"
done

# Each rule reads the file on stdin and prints a line number, a tab and a message
# for each finding.

# ---------- detector: retry-heuristic ----------

detect_retry() {
  detector_awk '# rule retry-heuristic
    {
      ln = NR
      # JS/TS / Mocha / Vitest / Jest
      if ($0 ~ /(\.retry[[:space:]]*\(|retries[[:space:]]*:[[:space:]]*[0-9]+|flaky[[:space:]]*:[[:space:]]*true)/) {
        printf "%d\tretry/flaky configuration in test file\n", ln
        next
      }
      # Java JUnit
      if ($0 ~ /(@RepeatedTest|@Retry|@Flaky)/) {
        printf "%d\tJUnit retry/flaky annotation\n", ln
        next
      }
      # Python pytest
      if ($0 ~ /(@pytest\.mark\.flaky|pytest\.mark\.flaky)/) {
        printf "%d\tpytest flaky marker\n", ln
        next
      }
      # Go testify
      if ($0 ~ /(retry\.Do|require\.Eventually|assert\.Eventually)/) {
        printf "%d\teventually/retry helper in Go test\n", ln
        next
      }
    }
  '
}

# ---------- detector: time-dependent-assertion ----------
# Heuristic: a time-API call within 5 lines of an assertion call.

detect_time_dependent() {
  detector_awk '# rule time-dependent-assertion
    # A time API between `expect(` and the next `)`, in one pass over the line.
    function time_in_expect(line,    part, n, i) {
      n = split(line, part, ")")
      for (i = 1; i <= n; i++) {
        if (match(part[i], /expect[[:space:]]*\(/) &&
            substr(part[i], RSTART + RLENGTH) ~ /Date\.now|performance\.now|System\.currentTimeMillis/) return 1
      }
      return 0
    }
    BEGIN { window = 5 }
    {
      ln = NR
      # Track last seen time-API call.
      if ($0 ~ /(Date\.now[[:space:]]*\(|setTimeout[[:space:]]*\(|setInterval[[:space:]]*\(|sleep[[:space:]]*\(|time\.sleep[[:space:]]*\(|Thread\.sleep[[:space:]]*\(|System\.currentTimeMillis[[:space:]]*\(|performance\.now[[:space:]]*\(|new[[:space:]]+Date[[:space:]]*\()/) {
        time_open = ln
        time_until = ln + window
        # Capture description for message.
        time_desc = $0
        sub(/^[[:space:]]+/, "", time_desc)
      }
      # Detect assertion within window after a time-API call.
      if ($0 ~ /(expect[[:space:]]*\(|^[[:space:]]*assert[[:space:]]*\(|[[:space:]]assert[[:space:]]*\(|assertTrue|assertFalse|assertEquals|assertThat|self\.assert|should\.|\.should[[:space:]]*\()/) {
        if (time_until && ln <= time_until) {
          printf "%d\tassertion within %d lines of time-API call (line %d)\n", ln, window, time_open
        }
      }
      # Direct time-in-assertion (single-line forms like `expect(Date.now() - start)`).
      if (/Date\.now|performance\.now|System\.currentTimeMillis/ && /expect[[:space:]]*\(/ && time_in_expect($0)) {
        printf "%d\ttime API used directly in assertion expression\n", ln
      }
    }
  '
}

# ---------- detector: shared-state-mutation ----------
# A write inside beforeAll/beforeEach/setUp/setUpClass to a name that has no
# corresponding reset in afterAll/afterEach/tearDown/tearDownClass within
# the same file. Heuristic — names of variables assigned in the setup block
# are tracked, then we search for the same name being re-assigned (or
# reset to a literal) in a teardown block.

detect_shared_state() {
  detector_awk '# rule shared-state-mutation
    BEGIN {
      in_setup = 0; setup_line = 0
      in_teardown = 0
      n_assign = 0
    }
    # Keep each name that stands before a "=" in a teardown block.
    function note_resets(line,    part, n, i) {
      n = split(line, part, "=")
      for (i = 1; i < n; i++) {
        sub(/[[:space:]]+$/, "", part[i])
        if (match(" " part[i], /[[:space:]][A-Za-z0-9_]+$/)) reset[substr(part[i], RSTART)] = 1
      }
    }
    function flush_setup(   i, name, line) {
      # For each name assigned in a setup block, check if a teardown block
      # assigns the same name.
      for (i = 1; i <= n_assign; i++) {
        name = assign_name[i]
        line = assign_line[i]
        if (!(name in reset)) {
          printf "%d\tsetup block writes to %s without reset in teardown\n", line, name
        }
      }
      n_assign = 0
      delete assign_name
      delete assign_line
    }
    {
      ln = NR
      raw = $0
      # Detect entry to setup block.
      if (raw ~ /(beforeAll|beforeEach|setUp[[:space:]]*\(|setUpClass[[:space:]]*\(|@BeforeAll|@BeforeEach|@Before)[[:space:]]*[\(\{:]/ ||
          raw ~ /^[[:space:]]*def[[:space:]]+(setUp|setUpClass)[[:space:]]*\(/ ||
          raw ~ /^[[:space:]]*(beforeAll|beforeEach)[[:space:]]*\(/ ) {
        in_setup = 1; depth = 0; setup_line = ln
      }
      # Detect entry to teardown block.
      if (raw ~ /(afterAll|afterEach|tearDown[[:space:]]*\(|tearDownClass[[:space:]]*\(|@AfterAll|@AfterEach|@After)[[:space:]]*[\(\{:]/ ||
          raw ~ /^[[:space:]]*def[[:space:]]+(tearDown|tearDownClass)[[:space:]]*\(/ ||
          raw ~ /^[[:space:]]*(afterAll|afterEach)[[:space:]]*\(/ ) {
        in_teardown = 1
      }
      # Inside setup: capture variable assignments at module scope (no leading "let|const|var" keyword in the LHS context).
      if (in_setup) {
        # Pattern: `<NAME> = <something>` or `<NAME>.push(...)` or `<NAME>.<key> = ...`
        if (raw ~ /^[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*(\.[A-Za-z_][A-Za-z0-9_]*[[:space:]]*)?(=|\.push[[:space:]]*\(|\.append[[:space:]]*\(|\.add[[:space:]]*\()/ ) {
          # Extract the leading identifier.
          s = raw
          sub(/^[[:space:]]+/, "", s)
          # Take chars up to first non-name char.
          name = ""
          for (i = 1; i <= length(s); i++) {
            c = substr(s, i, 1)
            if (c ~ /[A-Za-z0-9_]/) name = name c; else break
          }
          # Skip declared-locals: `let foo`, `const foo`, `var foo`.
          if (name != "" && name != "let" && name != "const" && name != "var" && name != "this" && name != "self") {
            n_assign++
            assign_name[n_assign] = name
            assign_line[n_assign] = ln
          }
        }
        # End-of-block heuristic: closing brace at column 0/1/2 OR `})` at start.
        if (raw ~ /^[[:space:]]?[[:space:]]?[[:space:]]?[[:space:]]?\}\)?[[:space:]]*$/) {
          in_setup = 0
        }
      }
      if (in_teardown) {
        note_resets(raw)
        if (raw ~ /^[[:space:]]?[[:space:]]?[[:space:]]?[[:space:]]?\}\)?[[:space:]]*$/) {
          in_teardown = 0
        }
      }
    }
    END {
      flush_setup()
    }
  '
}

# ---------- main scan ----------
detector_add_rule "rule retry-heuristic" retry-heuristic "" detect_retry <<'SAMPLE'
+it("a", { retries: 3 }, body);
+@RepeatedTest(5)
+@pytest.mark.flaky
+require.Eventually(t, done, wait, tick)
-it("b", body);
SAMPLE
detector_add_rule "rule time-dependent-assertion" time-dependent-assertion "" detect_time_dependent <<'SAMPLE'
-expect(0);
-start = Date.now();
+expect(elapsed);
-
-
-
-
-expect(late);
2expect(Date.now() - start);
SAMPLE
detector_add_rule "rule shared-state-mutation" shared-state-mutation "" detect_shared_state <<'SAMPLE'
-beforeAll(() => {
+  store.push(1);
-  kept = 1;
-    })
-  outside = 1;
-afterAll(() => {
-  kept = 0;
-}
SAMPLE

# shellcheck disable=SC2034  # read by the shared frame
severity_of() { SEVERITY=warning; }
detector_scan severity_of
detector_finish
