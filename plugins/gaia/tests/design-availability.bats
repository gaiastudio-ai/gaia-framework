#!/usr/bin/env bats
# design-availability.bats — structural tests for the design-availability
# classification sub-block in create-ux, design-review, add-feature and
# edit-ux, and for the dual-path unauthorized remediation wording across
# all four script sites.
#
# All tests must FAIL on a missing or broken target, never skip.
# No project-root .gaia/ access; all fixtures use mktemp.
# No internal identifiers in @test names.

bats_require_minimum_version 1.5.0

load 'test_helper.bash'

PLUGIN_ROOT="$BATS_TEST_DIRNAME/.."
SCRIPTS_DIR="$PLUGIN_ROOT/scripts"
SKILLS_DIR="$PLUGIN_ROOT/skills"
SKILL_MD_CUX="$SKILLS_DIR/gaia-create-ux/SKILL.md"
SKILL_MD_DR="$SKILLS_DIR/gaia-design-review/SKILL.md"
SKILL_MD_AF="$SKILLS_DIR/gaia-add-feature/SKILL.md"
SKILL_MD_UX="$SKILLS_DIR/gaia-edit-ux/SKILL.md"
PROBE_SCRIPT="$SCRIPTS_DIR/design-probe.sh"
STALE_DRIVER="$SCRIPTS_DIR/design-stale-transition.sh"
GATE_LIB="$SCRIPTS_DIR/lib/design-gate.sh"
DOC_DIR="$BATS_TEST_DIRNAME/../../../documentation"

setup() {
  common_setup
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT PROJECT_PATH CLAUDE_PLUGIN_ROOT
}

teardown() {
  common_teardown
}

# ---------------------------------------------------------------------------
# Portable helpers
# ---------------------------------------------------------------------------

fail() { printf '%s\n' "$1" >&2; return 1; }

# _extract_availability_subblock <file>
# Extracts the text between <!-- design-availability begin --> and
# <!-- design-availability end --> markers. Returns empty if absent.
_extract_availability_subblock() {
  awk '/<!-- design-availability begin -->/{p=1;next} /<!-- design-availability end -->/{p=0} p' "$1"
}

# _extract_availability_section <file>
# Extracts the full availability section from the heading
# ("Availability check" or "Integration availability") up to the
# <!-- availability-check end --> comment or the next heading (### or
# ##), whichever comes first. Returns empty if absent.
_extract_availability_section() {
  awk '
    /^\*\*Availability check\.\*\*|^### Precondition — Integration availability/ { p=1; print; next }
    p && (/^###[^#]|^## / || /<!-- availability-check end -->/) { exit }
    p { print }
  ' "$1"
}

# _assert_availability_identity <file> [<file> ...]
# Asserts the availability sub-block is present in every file,
# byte-identical across all of them, and free of design-probe
# references. Requires at least two files.
# Every assertion returns explicitly on failure — under bats `run`,
# errexit is off, so a bare `|| fail` would let the function return 0
# from a subsequent command.
_assert_availability_identity() {
  [ "$#" -ge 2 ] || { fail "identity helper requires at least two files"; return 1; }

  local ref_file="$1" ref_block
  ref_block="$(_extract_availability_subblock "$ref_file")"
  [ -n "$ref_block" ] \
    || { fail "availability sub-block missing from ${ref_file##*/}"; return 1; }

  if grep -qF 'design-probe.sh' <<< "$ref_block"; then
    fail "availability sub-block in ${ref_file##*/} must not reference design-probe.sh"
    return 1
  fi

  shift
  local f cur_block
  for f in "$@"; do
    cur_block="$(_extract_availability_subblock "$f")"
    [ -n "$cur_block" ] \
      || { fail "availability sub-block missing from ${f##*/}"; return 1; }

    diff <(printf '%s' "$ref_block") <(printf '%s' "$cur_block") >/dev/null 2>&1 \
      || { fail "availability sub-block differs between ${ref_file##*/} and ${f##*/}"; return 1; }
  done
}

# =========================================================================
# (AC4a) Classification sub-block identity across all four sites
# =========================================================================

@test "(AC4a) classification sub-block present and identical across all four sites" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"
  [ -f "$SKILL_MD_AF" ] || fail "add-feature SKILL.md not found"
  [ -f "$SKILL_MD_UX" ] || fail "edit-ux SKILL.md not found"

  _assert_availability_identity "$SKILL_MD_CUX" "$SKILL_MD_DR" "$SKILL_MD_AF" "$SKILL_MD_UX"
}

# =========================================================================
# (AC4b) create-ux and design-review blocks halt on missing/unauthorized
# =========================================================================

@test "(AC4b) create-ux and design-review blocks halt on missing and unauthorized" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Non-vacuity: the availability sub-block must exist
  local block_cux block_dr
  block_cux="$(_extract_availability_subblock "$SKILL_MD_CUX")"
  block_dr="$(_extract_availability_subblock "$SKILL_MD_DR")"
  [ -n "$block_cux" ] || fail "availability sub-block missing from create-ux — cannot check halt"
  [ -n "$block_dr" ] || fail "availability sub-block missing from design-review — cannot check halt"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # Extract the missing and unauthorized remediation text separately
  # The expected pattern is: On `missing`, halt with: "..." / On `unauthorized`, halt with: "..."
  local missing_cux missing_dr unauth_cux unauth_dr

  missing_cux="$(echo "$section_cux" | sed -n '/On.*missing.*halt/,/^$/p')" || true
  missing_dr="$(echo "$section_dr" | sed -n '/On.*missing.*halt/,/^$/p')" || true
  unauth_cux="$(echo "$section_cux" | sed -n '/On.*unauthorized.*halt/,/^$/p')" || true
  unauth_dr="$(echo "$section_dr" | sed -n '/On.*unauthorized.*halt/,/^$/p')" || true

  [ -n "$missing_cux" ] || fail "create-ux availability section should halt on missing"
  [ -n "$missing_dr" ] || fail "design-review availability section should halt on missing"
  [ -n "$unauth_cux" ] || fail "create-ux availability section should halt on unauthorized"
  [ -n "$unauth_dr" ] || fail "design-review availability section should halt on unauthorized"

  # The missing and unauthorized remediations must differ (M5 killer)
  if [ "$missing_cux" = "$unauth_cux" ]; then
    fail "create-ux missing and unauthorized remediations must differ"
  fi
  if [ "$missing_dr" = "$unauth_dr" ]; then
    fail "design-review missing and unauthorized remediations must differ"
  fi

  # --- Artifact-surface unauthorized branch ---
  # Non-vacuity: the named diagnostic literal must be present
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$unauth_cux" \
    || fail "create-ux unauthorized should contain the artifact named diagnostic"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$unauth_dr" \
    || fail "design-review unauthorized should contain the artifact named diagnostic"

  # Extract just the artifact branch text (from the diagnostic to 'For `designsync`')
  local art_unauth_cux art_unauth_dr
  art_unauth_cux="$(echo "$unauth_cux" | sed -n 's/.*\(Artifact surface unavailable for artifact-managed record[^"]*\)" For .designsync.*/\1/p')"
  art_unauth_dr="$(echo "$unauth_dr" | sed -n 's/.*\(Artifact surface unavailable for artifact-managed record[^"]*\)" For .designsync.*/\1/p')"
  [ -n "$art_unauth_cux" ] || fail "could not extract artifact unauthorized branch from create-ux"
  [ -n "$art_unauth_dr" ] || fail "could not extract artifact unauthorized branch from design-review"

  # Artifact branch must NOT mention /design-login or DesignSync
  if grep -qF '/design-login' <<<"$art_unauth_cux"; then
    fail "create-ux artifact unauthorized branch should not mention /design-login"
  fi
  if grep -qF '/design-login' <<<"$art_unauth_dr"; then
    fail "design-review artifact unauthorized branch should not mention /design-login"
  fi

  # --- DesignSync unauthorized branch ---
  # The full paragraph must still contain the designsync dual-path wording
  grep -qF '/design-login' <<<"$unauth_cux" \
    || fail "create-ux unauthorized remediation should mention /design-login for designsync"
  grep -q 'API-token sessions' <<<"$unauth_cux" \
    || fail "create-ux unauthorized remediation should say API-token sessions"
  grep -q 'grant design access when prompted' <<<"$unauth_cux" \
    || fail "create-ux unauthorized remediation should say grant design access when prompted"
  grep -qF '/design-login' <<<"$unauth_dr" \
    || fail "design-review unauthorized remediation should mention /design-login for designsync"
  grep -q 'API-token sessions' <<<"$unauth_dr" \
    || fail "design-review unauthorized remediation should say API-token sessions"
  grep -q 'grant design access when prompted' <<<"$unauth_dr" \
    || fail "design-review unauthorized remediation should say grant design access when prompted"
}

# =========================================================================
# (AC4c) availability blocks contain no design-probe reference
# =========================================================================

@test "(AC4c) availability blocks and sub-block contain no design-probe reference" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Non-vacuity guard: the sub-block must exist before we test its contents
  local block_cux block_dr
  block_cux="$(_extract_availability_subblock "$SKILL_MD_CUX")"
  block_dr="$(_extract_availability_subblock "$SKILL_MD_DR")"
  [ -n "$block_cux" ] || fail "availability sub-block missing from create-ux — non-vacuity guard"
  [ -n "$block_dr" ] || fail "availability sub-block missing from design-review — non-vacuity guard"

  # Extract the full section
  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # No design-probe.sh reference in the sub-block itself
  if grep -q 'design-probe\.sh' <<<"$block_cux"; then
    fail "create-ux availability sub-block must not reference design-probe.sh"
  fi
  if grep -q 'design-probe\.sh' <<<"$block_dr"; then
    fail "design-review availability sub-block must not reference design-probe.sh"
  fi

  # No positive usage of design-probe in the section (bash/run/source)
  if grep -qiE 'bash.*design-probe|run.*design-probe|source.*design-probe|fall back to.*design-probe|fallback.*design-probe' <<<"$section_cux"; then
    fail "create-ux availability section must not use design-probe.sh as a fallback"
  fi
  if grep -qiE 'bash.*design-probe|run.*design-probe|source.*design-probe|fall back to.*design-probe|fallback.*design-probe' <<<"$section_dr"; then
    fail "design-review availability section must not use design-probe.sh as a fallback"
  fi

  # No "own probe" / "its own probe" / "probe fallback"
  if grep -qiE 'own probe|its own probe|probe fallback' <<<"$section_cux"; then
    fail "create-ux availability section must not mention probe fallback"
  fi
  if grep -qiE 'own probe|its own probe|probe fallback' <<<"$section_dr"; then
    fail "design-review availability section must not mention probe fallback"
  fi

  # No --integration pass-through
  if grep -q '\-\-integration' <<<"$section_cux"; then
    fail "create-ux availability section must not have --integration pass-through"
  fi
  if grep -q '\-\-integration' <<<"$section_dr"; then
    fail "design-review availability section must not have --integration pass-through"
  fi
}

# =========================================================================
# (AC-EC4) all four unauthorized remediation sites name both paths
# =========================================================================

@test "(AC-EC4) all four unauthorized remediation sites name both paths in same order" {
  [ -f "$PROBE_SCRIPT" ] || fail "design-probe.sh not found"
  [ -f "$STALE_DRIVER" ] || fail "design-stale-transition.sh not found"
  [ -f "$GATE_LIB" ] || fail "lib/design-gate.sh not found"

  # The exact dual-path fragment that every site must contain
  local _dual_path='Run /design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)'

  # Site 1: design-probe.sh _MSG_UNAUTHORIZED
  local probe_line
  probe_line="$(grep '_MSG_UNAUTHORIZED=' "$PROBE_SCRIPT")"
  [ -n "$probe_line" ] || fail "design-probe.sh has no _MSG_UNAUTHORIZED"
  grep -qF "$_dual_path" <<<"$probe_line" \
    || fail "design-probe.sh unauthorized should contain the full dual-path wording"

  # Site 2: design-stale-transition.sh unauthorized printf
  local dst_line
  dst_line="$(grep 'unauthorized.*Run' "$STALE_DRIVER")"
  [ -n "$dst_line" ] || fail "design-stale-transition.sh has no unauthorized remediation line"
  grep -qF "$_dual_path" <<<"$dst_line" \
    || fail "design-stale-transition.sh unauthorized should contain the full dual-path wording"

  # Site 3: lib/design-gate.sh _dg_absent_remediation
  local absent_line
  absent_line="$(grep '_dg_absent_remediation=' "$GATE_LIB")"
  [ -n "$absent_line" ] || fail "design-gate.sh has no _dg_absent_remediation"
  grep -q 'design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)' <<<"$absent_line" \
    || fail "design-gate.sh absent remediation should contain the dual-path wording"

  # Site 4: lib/design-gate.sh _dg_halt_remediation
  local halt_line
  halt_line="$(grep '_dg_halt_remediation=' "$GATE_LIB")"
  [ -n "$halt_line" ] || fail "design-gate.sh has no _dg_halt_remediation"
  grep -q 'design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)' <<<"$halt_line" \
    || fail "design-gate.sh halt remediation should contain the dual-path wording"

  # Order check: design-login must appear before "grant design access" at each site
  local dl_pos gda_pos
  for line_var in "$probe_line" "$dst_line" "$absent_line" "$halt_line"; do
    dl_pos="$(echo "$line_var" | grep -bo 'design-login' | head -1 | cut -d: -f1)"
    gda_pos="$(echo "$line_var" | grep -bo 'grant design access' | head -1 | cut -d: -f1)"
    [ -n "$dl_pos" ] || fail "could not find design-login position"
    [ -n "$gda_pos" ] || fail "could not find grant design access position"
    [ "$dl_pos" -lt "$gda_pos" ] \
      || fail "design-login (pos $dl_pos) should appear before grant design access (pos $gda_pos)"
  done
}

# =========================================================================
# Bounded extraction: create-ux availability section excludes discovery text
# =========================================================================

@test "create-ux availability extraction is bounded and excludes discovery text" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"

  # Work on a copy so we can inject a sentinel
  local copy="$TEST_TMP/create-ux-SKILL.md"
  cp "$SKILL_MD_CUX" "$copy"

  # Inject a sentinel into the discovery text that follows the availability
  # paragraphs (the DesignSync error handling or the design-system discovery).
  # Use a line that cannot appear in real availability text.
  local sentinel="__AVAIL_SENTINEL__"
  # Place sentinel after the "does NOT use design-probe.sh" paragraph —
  # in the next non-empty paragraph (DesignSync authorization error handling).
  awk -v s="$sentinel" '
    /DesignSync authorization error handling/ && !done { print s; done=1 }
    { print }
  ' "$copy" > "$copy.tmp" && mv "$copy.tmp" "$copy"

  # Sentinel guard: confirm the sentinel was actually injected
  grep -qF -- "$sentinel" "$copy" \
    || fail "sentinel was not injected into create-ux copy — test is vacuous"

  local section
  section="$(_extract_availability_section "$copy")"
  [ -n "$section" ] || fail "availability section not found in create-ux copy"

  # Must be at most 20 lines
  local line_count
  line_count="$(printf '%s\n' "$section" | wc -l | tr -d ' ')"
  [ "$line_count" -le 20 ] \
    || fail "create-ux availability extraction is $line_count lines (expected <= 20)"

  # Sentinel must be absent (proves extraction is bounded)
  if grep -qF "$sentinel" <<<"$section"; then
    fail "create-ux extraction should not contain the sentinel — extraction is not bounded"
  fi

  # Discovery text must be absent
  if grep -q 'Discover an existing design system' <<<"$section"; then
    fail "create-ux extraction must not contain discovery text"
  fi
  if grep -q 'Pass 2' <<<"$section"; then
    fail "create-ux extraction must not contain Pass 2 reference"
  fi

  # list_projects must appear exactly once (the availability paragraph itself)
  local lp_count
  lp_count="$(printf '%s\n' "$section" | grep -c 'list_projects' || true)"
  [ "$lp_count" -eq 1 ] \
    || fail "expected exactly 1 list_projects in bounded extraction, got $lp_count"

  # Boundary pin: the "does NOT use design-probe.sh" sentence must be inside
  # the extraction. Moving the end comment above that paragraph would lose it.
  grep -qF 'does NOT use' <<< "$section" \
    || fail "extraction must include the design-probe exclusion sentence"
}

# =========================================================================
# Bounded extraction: design-review availability section excludes stale-resume
# =========================================================================

@test "design-review availability extraction is bounded and excludes stale-resume" {
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Work on a copy so we can inject a sentinel
  local copy="$TEST_TMP/design-review-SKILL.md"
  cp "$SKILL_MD_DR" "$copy"

  # Inject a sentinel into the Stale-resume section
  local sentinel="__AVAIL_SENTINEL__"
  awk -v s="$sentinel" '
    /^### Precondition — Stale-resume/ && !done { print; print s; done=1; next }
    { print }
  ' "$copy" > "$copy.tmp" && mv "$copy.tmp" "$copy"

  # Sentinel guard: confirm the sentinel was actually injected
  grep -qF -- "$sentinel" "$copy" \
    || fail "sentinel was not injected into design-review copy — test is vacuous"

  local section
  section="$(_extract_availability_section "$copy")"
  [ -n "$section" ] || fail "availability section not found in design-review copy"

  # Must be at most 20 lines
  local line_count
  line_count="$(printf '%s\n' "$section" | wc -l | tr -d ' ')"
  [ "$line_count" -le 20 ] \
    || fail "design-review availability extraction is $line_count lines (expected <= 20)"

  # Sentinel must be absent
  if grep -qF "$sentinel" <<<"$section"; then
    fail "design-review extraction should not contain the sentinel — extraction is not bounded"
  fi

  # Stale-resume heading itself must be absent
  if grep -q 'Stale-resume' <<<"$section"; then
    fail "design-review extraction must not contain Stale-resume text"
  fi
}

# =========================================================================
# Mutant: removing create-ux availability block fails identity check
# =========================================================================

@test "create-ux mutant with removed availability block fails identity check" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Generate mutant: delete the design-availability markers and everything
  # between them — the sub-block extraction should then return empty.
  local mutant="$TEST_TMP/mutant-create-ux.md"
  sed '/<!-- design-availability begin -->/,/<!-- design-availability end -->/d' \
    "$SKILL_MD_CUX" > "$mutant"

  # Mutant must fail the identity check with a "missing" message
  run _assert_availability_identity "$mutant" "$SKILL_MD_DR"
  [ "$status" -ne 0 ] \
    || fail "mutant create-ux should fail identity check but exited $status"
  grep -qF "missing" <<< "$output" \
    || fail "expected 'missing' in failure output, got: $output"
}

# =========================================================================
# Mutant: removing design-review availability block fails identity check
# =========================================================================

@test "design-review mutant with removed availability block fails identity check" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Generate mutant: delete the design-availability markers and everything
  # between them from design-review.
  local mutant="$TEST_TMP/mutant-design-review.md"
  sed '/<!-- design-availability begin -->/,/<!-- design-availability end -->/d' \
    "$SKILL_MD_DR" > "$mutant"

  # Mutant must fail the identity check with a "missing" message
  run _assert_availability_identity "$SKILL_MD_CUX" "$mutant"
  [ "$status" -ne 0 ] \
    || fail "mutant design-review should fail identity check but exited $status"
  grep -qF "missing" <<< "$output" \
    || fail "expected 'missing' in failure output, got: $output"
}

# =========================================================================
# Real skill texts pass availability identity check
# =========================================================================

@test "real skill texts pass availability identity check" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"
  [ -f "$SKILL_MD_AF" ] || fail "add-feature SKILL.md not found"
  [ -f "$SKILL_MD_UX" ] || fail "edit-ux SKILL.md not found"

  run _assert_availability_identity "$SKILL_MD_CUX" "$SKILL_MD_DR" "$SKILL_MD_AF" "$SKILL_MD_UX"
  [ "$status" -eq 0 ] \
    || fail "real files should pass identity check: $output"
}

# =========================================================================
# Mutant: one-byte change in availability block triggers differ failure
# =========================================================================

@test "one-byte mutant in availability block triggers differ failure" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"
  [ -f "$SKILL_MD_AF" ] || fail "add-feature SKILL.md not found"

  # Generate a mutant with a one-byte change inside the shared block.
  local mutant="$TEST_TMP/mutant-onebyte-dr.md"
  awk '
    /<!-- design-availability begin -->/ { inside=1 }
    /<!-- design-availability end -->/   { inside=0 }
    inside && !flipped && /available/ {
      sub(/available/, "availablX"); flipped=1
    }
    { print }
  ' "$SKILL_MD_DR" > "$mutant"

  # Place the mutant in the middle (not last) so a missing return-after-fail
  # in the helper would let the loop continue to a passing final file and
  # mask the failure.
  run _assert_availability_identity "$SKILL_MD_CUX" "$mutant" "$SKILL_MD_AF"
  [ "$status" -ne 0 ] \
    || fail "one-byte mutant should fail identity check"
  grep -qF "differs" <<< "$output" \
    || fail "expected 'differs' in failure output, got: $output"
}

# =========================================================================
# Mutant: design-probe smuggled into all copies triggers probe failure
# =========================================================================

@test "design-probe smuggled into shared block triggers probe failure" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Smuggle a design-probe.sh mention into the shared block of both files,
  # keeping them byte-identical so the diff check would pass — the probe
  # check must still catch it.
  local mut_cux="$TEST_TMP/mutant-probe-cux.md"
  local mut_dr="$TEST_TMP/mutant-probe-dr.md"

  _smuggle_probe() {
    awk '
      /<!-- design-availability begin -->/ { inside=1 }
      /<!-- design-availability end -->/ && inside && !injected {
        print "- Use design-probe.sh to verify."
        injected=1; inside=0
      }
      { print }
    ' "$1"
  }
  _smuggle_probe "$SKILL_MD_CUX" > "$mut_cux"
  _smuggle_probe "$SKILL_MD_DR" > "$mut_dr"

  run _assert_availability_identity "$mut_cux" "$mut_dr"
  [ "$status" -ne 0 ] \
    || fail "design-probe smuggle should fail identity check"
  grep -qF "design-probe" <<< "$output" \
    || fail "expected 'design-probe' in failure output, got: $output"
}

# =========================================================================
# Boundary pin: moving end comment above design-probe sentence goes red
# =========================================================================

@test "moving end comment above the design-probe exclusion sentence goes red" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"

  # Create a mutant where the end comment is moved one paragraph up —
  # placed right before the "does NOT use design-probe.sh" line.
  local mutant="$TEST_TMP/mutant-endcomment-cux.md"
  awk '
    /does NOT use.*design-probe/ && !injected {
      print "<!-- availability-check end -->"
      injected=1
    }
    /<!-- availability-check end -->/ && injected { next }
    { print }
  ' "$SKILL_MD_CUX" > "$mutant"

  local section
  section="$(_extract_availability_section "$mutant")"
  [ -n "$section" ] || fail "extraction returned empty for mutant"

  # The extraction should now be MISSING the exclusion sentence, proving
  # the boundary pin catches this move.
  if grep -qF 'does NOT use' <<< "$section"; then
    fail "mutant with moved end comment should lose the exclusion sentence"
  fi
}

# =========================================================================
# (AC1) create-ux availability check precedes first application-level call
# =========================================================================

@test "(AC1) create-ux availability check precedes first application-level Claude Design call" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"

  # Find the design-availability begin marker line
  local avail_line
  avail_line="$(grep -n '<!-- design-availability begin -->' "$SKILL_MD_CUX" | head -1 | cut -d: -f1)" || true
  [ -n "$avail_line" ] || fail "design-availability begin marker not found in create-ux"

  # Find the first application-level list_projects reference in the Steps section
  # (the availability block itself mentions list_projects for classification —
  # we need the SECOND occurrence which is the real application call in Pass 2)
  local steps_start
  steps_start="$(grep -n '^## Steps' "$SKILL_MD_CUX" | head -1 | cut -d: -f1)" || true
  [ -n "$steps_start" ] || fail "## Steps heading not found in create-ux"

  local app_call_line
  app_call_line="$(sed -n "${steps_start},\$p" "$SKILL_MD_CUX" \
    | grep -n 'list_projects' \
    | tail -1 \
    | cut -d: -f1)" || true
  [ -n "$app_call_line" ] || fail "no list_projects reference found after ## Steps"

  # Convert to absolute line number
  app_call_line=$((steps_start + app_call_line - 1))

  [ "$avail_line" -lt "$app_call_line" ] \
    || fail "availability marker (line $avail_line) must precede the application-level list_projects call (line $app_call_line)"
}

# =========================================================================
# (AC2) design-review availability check precedes stale-resume and Step 1
# =========================================================================

@test "(AC2) design-review availability check precedes stale-resume and Step 1" {
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local avail_line
  avail_line="$(grep -n '<!-- design-availability begin -->' "$SKILL_MD_DR" | head -1 | cut -d: -f1)" || true
  [ -n "$avail_line" ] || fail "design-availability begin marker not found in design-review"

  local stale_line
  stale_line="$(grep -n 'Precondition.*Stale-resume\|Precondition.*Stale.resume' "$SKILL_MD_DR" | head -1 | cut -d: -f1)" || true
  [ -n "$stale_line" ] || fail "Stale-resume precondition not found in design-review"

  local step1_line
  step1_line="$(grep -n '### Step 1' "$SKILL_MD_DR" | head -1 | cut -d: -f1)" || true
  [ -n "$step1_line" ] || fail "Step 1 heading not found in design-review"

  [ "$avail_line" -lt "$stale_line" ] \
    || fail "availability marker (line $avail_line) must precede stale-resume (line $stale_line)"
  [ "$stale_line" -lt "$step1_line" ] \
    || fail "stale-resume (line $stale_line) must precede Step 1 (line $step1_line)"
}

# =========================================================================
# (AC1) create-ux availability block does not use design-probe
# =========================================================================

@test "(AC1) create-ux availability block does not reference design-probe" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"

  local block
  block="$(_extract_availability_subblock "$SKILL_MD_CUX")"
  [ -n "$block" ] || fail "availability sub-block missing from create-ux — non-vacuity guard"

  # The sub-block itself must not reference design-probe
  if grep -q 'design-probe' <<<"$block"; then
    fail "create-ux availability sub-block must not reference design-probe"
  fi

  # The section must not positively use design-probe (bash/run/source/fallback)
  local section
  section="$(_extract_availability_section "$SKILL_MD_CUX")"
  [ -n "$section" ] || fail "availability section not found in create-ux"

  if grep -qiE 'bash.*design-probe|run.*design-probe|source.*design-probe|fall back to.*design-probe|fallback.*design-probe' <<<"$section"; then
    fail "create-ux availability section must not use design-probe as a fallback"
  fi
}

# =========================================================================
# (AC2) design-review availability block does not use design-probe
# =========================================================================

@test "(AC2) design-review availability block does not reference design-probe" {
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local block
  block="$(_extract_availability_subblock "$SKILL_MD_DR")"
  [ -n "$block" ] || fail "availability sub-block missing from design-review — non-vacuity guard"

  # The sub-block itself must not reference design-probe
  if grep -q 'design-probe' <<<"$block"; then
    fail "design-review availability sub-block must not reference design-probe"
  fi

  # The section must not positively use design-probe
  local section
  section="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section" ] || fail "availability section not found in design-review"

  if grep -qiE 'bash.*design-probe|run.*design-probe|source.*design-probe|fall back to.*design-probe|fallback.*design-probe' <<<"$section"; then
    fail "design-review availability section must not use design-probe as a fallback"
  fi
}

# =========================================================================
# (AC4c) create-ux and design-review have no --integration pass-through
# =========================================================================

@test "(AC4c) create-ux and design-review availability blocks have no --integration pass-through" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  # Non-vacuity
  local block_cux block_dr
  block_cux="$(_extract_availability_subblock "$SKILL_MD_CUX")"
  block_dr="$(_extract_availability_subblock "$SKILL_MD_DR")"
  [ -n "$block_cux" ] || fail "availability sub-block missing from create-ux — non-vacuity guard"
  [ -n "$block_dr" ] || fail "availability sub-block missing from design-review — non-vacuity guard"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  if grep -q '\-\-integration' <<<"$section_cux"; then
    fail "create-ux availability section must not have --integration"
  fi
  if grep -q '\-\-integration' <<<"$section_dr"; then
    fail "design-review availability section must not have --integration"
  fi
}

# =========================================================================
# (AC3) design-probe unauthorized message names both session types
# =========================================================================

@test "(AC3) design-probe unauthorized message names both session types" {
  [ -f "$PROBE_SCRIPT" ] || fail "design-probe.sh not found"

  local msg_line
  msg_line="$(grep '_MSG_UNAUTHORIZED=' "$PROBE_SCRIPT")"
  [ -n "$msg_line" ] || fail "design-probe.sh has no _MSG_UNAUTHORIZED"

  grep -qF 'Run /design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)' <<<"$msg_line" \
    || fail "design-probe.sh unauthorized should contain the full dual-path wording"
}

# =========================================================================
# (AC3) design-stale-transition unauthorized names both session types
# =========================================================================

@test "(AC3) design-stale-transition unauthorized message names both session types" {
  [ -f "$STALE_DRIVER" ] || fail "design-stale-transition.sh not found"

  local unauth_line
  unauth_line="$(grep 'unauthorized.*Run\|unauthorized.*design-login' "$STALE_DRIVER")"
  [ -n "$unauth_line" ] || fail "design-stale-transition.sh has no unauthorized remediation line"

  grep -qF 'Run /design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)' <<<"$unauth_line" \
    || fail "stale-transition unauthorized should contain the full dual-path wording"
}

# =========================================================================
# (AC3) design-gate absent-record remediation names both session types
# =========================================================================

@test "(AC3) design-gate absent-record remediation names both session types" {
  [ -f "$GATE_LIB" ] || fail "lib/design-gate.sh not found"

  local absent_line
  absent_line="$(grep '_dg_absent_remediation=' "$GATE_LIB")"
  [ -n "$absent_line" ] || fail "design-gate.sh has no _dg_absent_remediation"

  grep -q 'design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)' <<<"$absent_line" \
    || fail "design-gate.sh absent remediation should contain the dual-path wording"
}

# =========================================================================
# (AC3) design-gate state-based halt remediation names both session types
# =========================================================================

@test "(AC3) design-gate state-based halt remediation names both session types" {
  [ -f "$GATE_LIB" ] || fail "lib/design-gate.sh not found"

  local halt_line
  halt_line="$(grep '_dg_halt_remediation=' "$GATE_LIB")"
  [ -n "$halt_line" ] || fail "design-gate.sh has no _dg_halt_remediation"

  grep -q 'design-login (API-token sessions), or grant design access when prompted (claude.ai sessions)' <<<"$halt_line" \
    || fail "design-gate.sh halt remediation should contain the dual-path wording"
}

# =========================================================================
# Doc-sync tests
# =========================================================================

@test "(AC1) create-ux doc page documents availability halt" {
  local doc_page="$DOC_DIR/commands/gaia-create-ux.html"
  [ -s "$doc_page" ] || fail "create-ux doc page not found at documentation/commands/gaia-create-ux.html"

  local ts_section
  ts_section="$(sed -n '/<section id="troubleshooting">/,/<\/section>/p' "$doc_page")"
  [ -n "$ts_section" ] || fail "troubleshooting section not found in create-ux doc page"

  grep -qi 'unavailable\|unauthorized' <<<"$ts_section" \
    || fail "create-ux doc page troubleshooting should mention unavailable or unauthorized"
}

@test "(AC2) design-review doc page documents availability halt" {
  local doc_page="$DOC_DIR/commands/gaia-design-review.html"
  [ -s "$doc_page" ] || fail "design-review doc page not found at documentation/commands/gaia-design-review.html"

  local ts_section
  ts_section="$(sed -n '/<section id="troubleshooting">/,/<\/section>/p' "$doc_page")"
  [ -n "$ts_section" ] || fail "troubleshooting section not found in design-review doc page"

  grep -qi 'unavailable\|unauthorized' <<<"$ts_section" \
    || fail "design-review doc page troubleshooting should mention unavailable or unauthorized"
}

@test "(AC3) design-lifecycle page documents availability check with both paths" {
  local doc_page="$DOC_DIR/design-lifecycle.html"
  [ -s "$doc_page" ] || fail "design-lifecycle.html not found"

  grep -q 'design-login' "$doc_page" \
    || fail "design-lifecycle.html should mention design-login"
  grep -qi 'grant.*design access' "$doc_page" \
    || fail "design-lifecycle.html should mention granting design access"
}

# =========================================================================
# Surface-conditional halt text — named diagnostic and surface routing
# =========================================================================

@test "artifact-surface missing halt uses named diagnostic literal in create-ux and design-review" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$section_cux" \
    || fail "create-ux missing halt should contain the named diagnostic literal"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$section_dr" \
    || fail "design-review missing halt should contain the named diagnostic literal"
}

@test "artifact-surface unauthorized halt uses named diagnostic form in create-ux and design-review" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$section_cux" \
    || fail "create-ux unauthorized halt should contain the named diagnostic form"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$section_dr" \
    || fail "design-review unauthorized halt should contain the named diagnostic form"
}

@test "artifact-branch halt text has no /design-login or DesignSync" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # Extract the WHOLE artifact-branch text for both missing and unauthorized
  # halts. Each halt paragraph has the form:
  #   On `...`, halt. For `artifact` ...: "Artifact surface ...: ...". For `designsync`: ...
  # We extract from the opening quote after "For `artifact`" through the
  # closing `."` before `For `designsync``.

  # --- Missing halt: artifact branch ---
  local art_miss_cux art_miss_dr
  art_miss_cux="$(echo "$section_cux" | sed -n '/On.*missing.*halt/s/.*For .artifact.[^"]*"\([^"]*\)".*/\1/p')"
  art_miss_dr="$(echo "$section_dr" | sed -n '/On.*missing.*halt/s/.*For .artifact.[^"]*"\([^"]*\)".*/\1/p')"
  [ -n "$art_miss_cux" ] || fail "could not extract artifact missing branch from create-ux"
  [ -n "$art_miss_dr" ] || fail "could not extract artifact missing branch from design-review"

  # Must contain the AC11 named diagnostic and the specific reason
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$art_miss_cux" \
    || fail "create-ux artifact missing branch must contain the named diagnostic"
  grep -qF 'could not be reached' <<<"$art_miss_cux" \
    || fail "create-ux artifact missing branch must contain the specific reason"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$art_miss_dr" \
    || fail "design-review artifact missing branch must contain the named diagnostic"
  grep -qF 'could not be reached' <<<"$art_miss_dr" \
    || fail "design-review artifact missing branch must contain the specific reason"

  # Must NOT contain /design-login or DesignSync
  if grep -qF '/design-login' <<<"$art_miss_cux"; then
    fail "create-ux artifact missing branch should not mention /design-login"
  fi
  if grep -qiF 'DesignSync' <<<"$art_miss_cux"; then
    fail "create-ux artifact missing branch should not mention DesignSync"
  fi
  if grep -qF '/design-login' <<<"$art_miss_dr"; then
    fail "design-review artifact missing branch should not mention /design-login"
  fi
  if grep -qiF 'DesignSync' <<<"$art_miss_dr"; then
    fail "design-review artifact missing branch should not mention DesignSync"
  fi

  # --- Unauthorized halt: artifact branch ---
  local art_unauth_cux art_unauth_dr
  art_unauth_cux="$(echo "$section_cux" | sed -n '/On.*unauthorized.*halt/s/.*For .artifact.[^"]*"\([^"]*\)".*/\1/p')"
  art_unauth_dr="$(echo "$section_dr" | sed -n '/On.*unauthorized.*halt/s/.*For .artifact.[^"]*"\([^"]*\)".*/\1/p')"
  [ -n "$art_unauth_cux" ] || fail "could not extract artifact unauthorized branch from create-ux"
  [ -n "$art_unauth_dr" ] || fail "could not extract artifact unauthorized branch from design-review"

  # Must contain the named diagnostic and the specific reason
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$art_unauth_cux" \
    || fail "create-ux artifact unauthorized branch must contain the named diagnostic"
  grep -qF 'not authorized' <<<"$art_unauth_cux" \
    || fail "create-ux artifact unauthorized branch must contain the specific reason"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$art_unauth_dr" \
    || fail "design-review artifact unauthorized branch must contain the named diagnostic"
  grep -qF 'not authorized' <<<"$art_unauth_dr" \
    || fail "design-review artifact unauthorized branch must contain the specific reason"

  # Must NOT contain /design-login or DesignSync
  if grep -qF '/design-login' <<<"$art_unauth_cux"; then
    fail "create-ux artifact unauthorized branch should not mention /design-login"
  fi
  if grep -qiF 'DesignSync' <<<"$art_unauth_cux"; then
    fail "create-ux artifact unauthorized branch should not mention DesignSync"
  fi
  if grep -qF '/design-login' <<<"$art_unauth_dr"; then
    fail "design-review artifact unauthorized branch should not mention /design-login"
  fi
  if grep -qiF 'DesignSync' <<<"$art_unauth_dr"; then
    fail "design-review artifact unauthorized branch should not mention DesignSync"
  fi
}

@test "designsync-surface halt text keeps /design-login in create-ux and design-review" {
  # Regression guard — passes on current code
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  grep -qF '/design-login' <<<"$section_cux" \
    || fail "create-ux should still mention /design-login for designsync path"
  grep -qF '/design-login' <<<"$section_dr" \
    || fail "design-review should still mention /design-login for designsync path"
}

@test "attestation preamble is surface-conditional in both edit-ux and add-feature" {
  [ -f "$SKILL_MD_UX" ] || fail "edit-ux SKILL.md not found"
  [ -f "$SKILL_MD_AF" ] || fail "add-feature SKILL.md not found"

  # Extract the attestation block between design-attestation begin/end markers
  local att_ux att_af
  att_ux="$(awk '/<!-- design-attestation begin -->/{p=1;next} /<!-- design-attestation end -->/{p=0} p' "$SKILL_MD_UX")"
  att_af="$(awk '/<!-- design-attestation begin -->/{p=1;next} /<!-- design-attestation end -->/{p=0} p' "$SKILL_MD_AF")"
  [ -n "$att_ux" ] || fail "attestation block missing from edit-ux SKILL.md"
  [ -n "$att_af" ] || fail "attestation block missing from add-feature SKILL.md"

  # Both must contain the built-in Artifact list call reference
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'Artifact `list`' <<<"$att_ux" \
    || fail "edit-ux attestation block should reference built-in Artifact list call"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'Artifact `list`' <<<"$att_af" \
    || fail "add-feature attestation block should reference built-in Artifact list call"

  # Both must contain a DesignSync list_projects reference
  grep -qF 'list_projects' <<<"$att_ux" \
    || fail "edit-ux attestation block should reference list_projects"
  grep -qF 'list_projects' <<<"$att_af" \
    || fail "add-feature attestation block should reference list_projects"

  # The opening sentence (first non-empty line) must NOT contain bare list_projects
  # — it should be surface-neutral
  local first_line_ux first_line_af
  first_line_ux="$(echo "$att_ux" | grep -v '^$' | head -1)"
  first_line_af="$(echo "$att_af" | grep -v '^$' | head -1)"

  if grep -qF 'list_projects' <<<"$first_line_ux"; then
    fail "edit-ux attestation opening should not contain bare list_projects (must be surface-neutral)"
  fi
  if grep -qF 'list_projects' <<<"$first_line_af"; then
    fail "add-feature attestation opening should not contain bare list_projects (must be surface-neutral)"
  fi
}

# =========================================================================
# Surface-conditional tool routing in create-ux and design-review
# =========================================================================

# _extract_artifact_clause SECTION — extract the artifact routing clause.
# Returns the text between "When `artifact`," and the semicolon before "when `designsync`".
_extract_artifact_clause() {
  printf '%s\n' "$1" | sed -n "s/.*\(When \`artifact\`[^;]*\);.*/\1/p" | head -1
}

# _extract_designsync_clause SECTION — extract the designsync routing clause.
_extract_designsync_clause() {
  printf '%s\n' "$1" | sed -n "s/.*; *\(when \`designsync\`[^.]*\)\..*/\1/p" | head -1
}

@test "artifact path uses Artifact list call and list_projects is confined to designsync branch" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # Pin the exact artifact clause
  local art_cux art_dr
  art_cux="$(_extract_artifact_clause "$section_cux")"
  art_dr="$(_extract_artifact_clause "$section_dr")"
  [ -n "$art_cux" ] || fail "create-ux artifact routing clause not found"
  [ -n "$art_dr" ] || fail "design-review artifact routing clause not found"

  # Artifact clause must reference the built-in Artifact list call
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'Artifact `list` call' <<<"$art_cux" \
    || fail "create-ux artifact clause must reference the built-in Artifact list call"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'Artifact `list` call' <<<"$art_dr" \
    || fail "design-review artifact clause must reference the built-in Artifact list call"

  # Artifact clause must NOT contain list_projects
  if grep -qF 'list_projects' <<<"$art_cux"; then
    fail "create-ux artifact clause must not contain list_projects"
  fi
  if grep -qF 'list_projects' <<<"$art_dr"; then
    fail "design-review artifact clause must not contain list_projects"
  fi

  # Pin the exact designsync clause
  local ds_cux ds_dr
  ds_cux="$(_extract_designsync_clause "$section_cux")"
  ds_dr="$(_extract_designsync_clause "$section_dr")"
  [ -n "$ds_cux" ] || fail "create-ux designsync routing clause not found"
  [ -n "$ds_dr" ] || fail "design-review designsync routing clause not found"

  # Designsync clause must reference list_projects
  grep -qF 'list_projects' <<<"$ds_cux" \
    || fail "create-ux designsync clause must reference list_projects"
  grep -qF 'list_projects' <<<"$ds_dr" \
    || fail "design-review designsync clause must reference list_projects"
}

@test "availability section reads design_system_project.surface to route the call" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # Pin the exact surface-read sentence
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'Read `design_system_project.surface` from the design record' <<<"$section_cux" \
    || fail "create-ux must contain the exact surface-read sentence"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'Read `design_system_project.surface` from the design record' <<<"$section_dr" \
    || fail "design-review must contain the exact surface-read sentence"
}

@test "missing bullet covers timeout and tool-not-found for the Artifact call with halt" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # Pin the full missing bullet line (timeout, tool not found, etc.)
  local missing_bullet
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  missing_bullet='- `missing` — the call failed for any other reason (timeout, tool not found, etc.).'
  grep -qF -- "$missing_bullet" <<<"$section_cux" \
    || fail "create-ux must contain the exact missing bullet with timeout and tool not found"
  grep -qF -- "$missing_bullet" <<<"$section_dr" \
    || fail "design-review must contain the exact missing bullet with timeout and tool not found"

  # timeout must NOT appear in the available or unauthorized bullets
  local avail_bullet_cux avail_bullet_dr unauth_bullet_cux unauth_bullet_dr
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  avail_bullet_cux="$(grep -F '`available`' <<<"$section_cux" | grep '^- ' || true)"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  avail_bullet_dr="$(grep -F '`available`' <<<"$section_dr" | grep '^- ' || true)"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  unauth_bullet_cux="$(grep -F '`unauthorized`' <<<"$section_cux" | grep '^- ' || true)"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  unauth_bullet_dr="$(grep -F '`unauthorized`' <<<"$section_dr" | grep '^- ' || true)"

  if grep -qF 'timeout' <<<"$avail_bullet_cux"; then
    fail "create-ux available bullet must not mention timeout"
  fi
  if grep -qF 'timeout' <<<"$avail_bullet_dr"; then
    fail "design-review available bullet must not mention timeout"
  fi
  if grep -qF 'timeout' <<<"$unauth_bullet_cux"; then
    fail "create-ux unauthorized bullet must not mention timeout"
  fi
  if grep -qF 'timeout' <<<"$unauth_bullet_dr"; then
    fail "design-review unauthorized bullet must not mention timeout"
  fi

  # On missing, the section must halt (not warn)
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'On `missing`, halt.' <<<"$section_cux" \
    || fail "create-ux must halt on missing (exact wording)"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'On `missing`, halt.' <<<"$section_dr" \
    || fail "design-review must halt on missing (exact wording)"

  # The artifact missing halt says "absent or unreachable" covering no-result and unreachable
  grep -qF 'absent or unreachable' <<<"$section_cux" \
    || fail "create-ux artifact halt must say absent or unreachable"
  grep -qF 'absent or unreachable' <<<"$section_dr" \
    || fail "design-review artifact halt must say absent or unreachable"

  # The artifact missing halt must contain the named diagnostic
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$section_cux" \
    || fail "create-ux artifact missing halt must exist"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$section_dr" \
    || fail "design-review artifact missing halt must exist"
}

@test "both missing and unauthorized artifact halts use the unavailable diagnostic literal and stay distinguishable" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"
  [ -f "$SKILL_MD_DR" ] || fail "design-review SKILL.md not found"

  local section_cux section_dr
  section_cux="$(_extract_availability_section "$SKILL_MD_CUX")"
  section_dr="$(_extract_availability_section "$SKILL_MD_DR")"
  [ -n "$section_cux" ] || fail "availability section not found in create-ux"
  [ -n "$section_dr" ] || fail "availability section not found in design-review"

  # Extract missing and unauthorized halt paragraphs
  local miss_cux miss_dr unauth_cux unauth_dr
  miss_cux="$(echo "$section_cux" | sed -n '/On.*missing.*halt/,/^$/p')"
  miss_dr="$(echo "$section_dr" | sed -n '/On.*missing.*halt/,/^$/p')"
  unauth_cux="$(echo "$section_cux" | sed -n '/On.*unauthorized.*halt/,/^$/p')"
  unauth_dr="$(echo "$section_dr" | sed -n '/On.*unauthorized.*halt/,/^$/p')"
  [ -n "$miss_cux" ] || fail "create-ux missing halt paragraph not found"
  [ -n "$miss_dr" ] || fail "design-review missing halt paragraph not found"
  [ -n "$unauth_cux" ] || fail "create-ux unauthorized halt paragraph not found"
  [ -n "$unauth_dr" ] || fail "design-review unauthorized halt paragraph not found"

  # Both missing halts must start with the unavailable diagnostic literal
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$miss_cux" \
    || fail "create-ux missing halt should begin with the unavailable diagnostic literal"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$miss_dr" \
    || fail "design-review missing halt should begin with the unavailable diagnostic literal"

  # Both unauthorized halts must ALSO start with the unavailable diagnostic literal
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$unauth_cux" \
    || fail "create-ux unauthorized halt should use the unavailable diagnostic literal"
  grep -qF 'Artifact surface unavailable for artifact-managed record' <<<"$unauth_dr" \
    || fail "design-review unauthorized halt should use the unavailable diagnostic literal"

  # Neither unauthorized halt should contain the old 'unauthorized' diagnostic form
  if grep -qF 'Artifact surface unauthorized for artifact-managed record' <<<"$unauth_cux"; then
    fail "create-ux unauthorized halt must not use the old unauthorized diagnostic form"
  fi
  if grep -qF 'Artifact surface unauthorized for artifact-managed record' <<<"$unauth_dr"; then
    fail "design-review unauthorized halt must not use the old unauthorized diagnostic form"
  fi

  # The unauthorized halt must still carry its unauthorized-specific reason
  grep -qF 'not authorized' <<<"$unauth_cux" \
    || fail "create-ux unauthorized halt must still contain its unauthorized reason"
  grep -qF 'not authorized' <<<"$unauth_dr" \
    || fail "design-review unauthorized halt must still contain its unauthorized reason"

  # The two cases (missing vs unauthorized) must remain distinguishable
  if [ "$miss_cux" = "$unauth_cux" ]; then
    fail "create-ux missing and unauthorized halts must differ"
  fi
  if [ "$miss_dr" = "$unauth_dr" ]; then
    fail "design-review missing and unauthorized halts must differ"
  fi
}

# =========================================================================
# No-record default routes to artifact surface and halts attach or-no-record
# to the artifact branch exclusively
# =========================================================================

@test "no-record default routes to artifact surface and halts attach or-no-record to artifact branch" {
  [ -f "$SKILL_MD_CUX" ] || fail "create-ux SKILL.md not found"

  local section
  section="$(_extract_availability_section "$SKILL_MD_CUX")"
  [ -n "$section" ] || fail "availability section not found in create-ux"

  # --- Surface-read sentence: no-record default is artifact, v1 default is designsync ---
  local surface_sentence
  surface_sentence="$(grep -F 'design_system_project.surface' <<<"$section" | head -1)"
  [ -n "$surface_sentence" ] || fail "surface-read sentence not found in availability section"

  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'default `artifact` when no record exists' <<<"$surface_sentence" \
    || fail "surface-read sentence must state no-record default is artifact"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'v1 records default to `designsync`' <<<"$surface_sentence" \
    || fail "surface-read sentence must state v1 records default to designsync"

  # --- Missing halt: "(or no record)" on artifact branch, not on designsync ---
  local missing_para
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  missing_para="$(printf '%s\n' "$section" | sed -n '/On.*`missing`.*halt/,/^$/p')" || true
  [ -n "$missing_para" ] || fail "missing halt paragraph not found"

  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'For `artifact` (or no record):' <<<"$missing_para" \
    || fail "missing halt must attach (or no record) to the artifact branch"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  if grep -qF 'For `designsync` (or no record)' <<<"$missing_para"; then
    fail "missing halt must NOT attach (or no record) to the designsync branch"
  fi

  # --- Unauthorized halt: "(or no record)" on artifact branch, not on designsync ---
  local unauth_para
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  unauth_para="$(printf '%s\n' "$section" | sed -n '/On.*`unauthorized`.*halt/,/^$/p')" || true
  [ -n "$unauth_para" ] || fail "unauthorized halt paragraph not found"

  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  grep -qF 'For `artifact` (or no record):' <<<"$unauth_para" \
    || fail "unauthorized halt must attach (or no record) to the artifact branch"
  # shellcheck disable=SC2016 # Markdown backticks are matched literally (grep -F / sed address); no expansion intended
  if grep -qF 'For `designsync` (or no record)' <<<"$unauth_para"; then
    fail "unauthorized halt must NOT attach (or no record) to the designsync branch"
  fi
}
