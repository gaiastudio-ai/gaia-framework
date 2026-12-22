#!/usr/bin/env bats
# design-record.bats — sole-writer, state machine, audit trail, convergence.
#
# Public functions covered: main, cmd_init, cmd_show, cmd_status,
# cmd_transition, cmd_approve, cmd_add_review, cmd_add_override,
# cmd_not_applicable, cmd_check_convergence, cmd_verify_integrity,
# validate_record.

load 'test_helper.bash'

# fail MSG — abort the current test with a diagnostic message.
# Not a bats built-in; we define it here.
fail() { printf '%s\n' "$1" >&2; return 1; }

# ---------------------------------------------------------------------------
# Portable helpers — work on both macOS and Linux
# ---------------------------------------------------------------------------

_sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

_sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum | awk '{print $1}'
  else
    shasum -a 256 | awk '{print $1}'
  fi
}

_file_inode() {
  if stat --version >/dev/null 2>&1; then
    stat -c '%i' "$1"
  else
    stat -f '%i' "$1"
  fi
}

_file_mtime() {
  if stat --version >/dev/null 2>&1; then
    stat -c '%Y' "$1"
  else
    stat -f '%m' "$1"
  fi
}

_file_size() {
  if stat --version >/dev/null 2>&1; then
    stat -c '%s' "$1"
  else
    stat -f '%z' "$1"
  fi
}

# assert_record_unchanged FILE SHA INODE MTIME SIZE
# Prove no I/O occurred: sha256, inode, mtime, size all identical.
assert_record_unchanged() {
  local file="$1" pre_sha="$2" pre_inode="$3" pre_mtime="$4" pre_size="$5"
  local post_sha post_inode post_mtime post_size
  post_sha="$(_sha256_file "$file")"
  post_inode="$(_file_inode "$file")"
  post_mtime="$(_file_mtime "$file")"
  post_size="$(_file_size "$file")"
  [ "$pre_sha" = "$post_sha" ] || {
    printf 'sha256 changed: %s -> %s\n' "$pre_sha" "$post_sha" >&2; return 1; }
  [ "$pre_inode" = "$post_inode" ] || {
    printf 'inode changed: %s -> %s\n' "$pre_inode" "$post_inode" >&2; return 1; }
  [ "$pre_mtime" = "$post_mtime" ] || {
    printf 'mtime changed: %s -> %s\n' "$pre_mtime" "$post_mtime" >&2; return 1; }
  [ "$pre_size" = "$post_size" ] || {
    printf 'size changed: %s -> %s\n' "$pre_size" "$post_size" >&2; return 1; }
}

# assert_no_lock_or_tmp DIR BASENAME
# Prove no lock or tmpfile sibling was created.
assert_no_lock_or_tmp() {
  local dir="$1" base="$2"
  local found
  found="$(ls -1 "$dir" 2>/dev/null | grep -E "^${base}\.(lock|tmp\.)" || true)"
  [ -z "$found" ] || {
    printf 'unexpected lock/tmp siblings: %s\n' "$found" >&2; return 1; }
}

# capture_record_state FILE — sets PRE_SHA, PRE_INODE, PRE_MTIME, PRE_SIZE
capture_record_state() {
  PRE_SHA="$(_sha256_file "$1")"
  PRE_INODE="$(_file_inode "$1")"
  PRE_MTIME="$(_file_mtime "$1")"
  PRE_SIZE="$(_file_size "$1")"
}

# assert_script_exists — guard used by every test that invokes the writer.
assert_script_exists() {
  [ -x "$SCRIPT" ] || fail "design-record.sh does not exist or is not executable"
}

# make_barrier — create a named fifo; sets BARRIER.
make_barrier() {
  BARRIER="$(mktemp -u "$TEST_TMP/barrier.XXXXXX")"
  mkfifo "$BARRIER"
}

# release_barrier N — unblock N waiters simultaneously.
release_barrier() {
  local n="$1" i
  for i in $(seq 1 "$n"); do echo go; done > "$BARRIER"
}

# _extract_fn_body FUNCNAME FILE — extract a shell function body from FILE.
# Captures from the `funcname() {` header to the matching `^}$` closing brace.
# Fails loudly if the body is empty, preventing silently vacuous static tests.
_extract_fn_body() {
  local funcname="$1" file="$2"
  local body
  body="$(awk "/^${funcname}\\(\\)/{p=1} p{print} p && /^}\$/{exit}" "$file" 2>/dev/null)"
  [ -n "$body" ] || fail "_extract_fn_body: function '$funcname' not found or empty in $file"
  printf '%s' "$body"
}

# ---------------------------------------------------------------------------
# Fixture helpers
# ---------------------------------------------------------------------------

# seed_roster_gaia — create .gaia/custom/stakeholders/ with tagged files
seed_roster_gaia() {
  local roster_dir="$TEST_TMP/.gaia/custom/stakeholders"
  mkdir -p "$roster_dir"
  cat > "$roster_dir/stakeholder-A.md" <<'STAKE'
---
name: "Stakeholder A"
slug: stakeholder-A
tags: [design, ux]
---
STAKE
  cat > "$roster_dir/stakeholder-B.md" <<'STAKE'
---
name: "Stakeholder B"
slug: stakeholder-B
tags: [ux]
---
STAKE
}

# seed_roster_legacy — create custom/stakeholders/ (legacy path)
seed_roster_legacy() {
  local roster_dir="$TEST_TMP/custom/stakeholders"
  mkdir -p "$roster_dir"
  cat > "$roster_dir/stakeholder-L1.md" <<'STAKE'
---
name: "Legacy Stakeholder L1"
slug: stakeholder-L1
tags: [design]
---
STAKE
}

# seed_minimal_record STATE ITERATION — write a minimal valid record
seed_minimal_record() {
  local state="${1:-draft}" iteration="${2:-1}"
  mkdir -p "$STATE_DIR"
  cat > "$RECORD" <<EOF
schema_version: "1.0"
applicability: applicable
design_state: "$state"
iteration: $iteration
project:
  reference: "test-project-ref"
  discovered_via: "created"
  questionnaire_record: ".gaia/artifacts/planning-artifacts/ux-design/design-questionnaire.md"
reviews: []
approvals: []
overrides: []
audit: []
audit_head:
  count: 0
  last_digest: ""
EOF
}

# seed_review_with_roster — seed a review-state record with the gaia roster.
# Most mutation tests start from this combination.
seed_review_with_roster() {
  seed_minimal_record "review" 1
  seed_roster_gaia
}

# seed_record_with_audit STATE ITERATION N_ENTRIES — record with N audit entries
seed_record_with_audit() {
  local state="${1:-draft}" iteration="${2:-1}" n_entries="${3:-3}"
  seed_minimal_record "$state" "$iteration"
  local audit_yaml="" i
  for i in $(seq 1 "$n_entries"); do
    audit_yaml="${audit_yaml}
  - at: \"2026-01-0${i}T00:00:00Z\"
    actor: \"test-actor\"
    event: \"state-transition\"
    from: \"draft\"
    to: \"review\"
    design_state: \"review\"
    iteration: $iteration
    _digest: \"placeholder-digest-$i\""
  done
  yq -i ".audit = [${audit_yaml}]" "$RECORD"
  yq -i ".audit_head.count = $n_entries" "$RECORD"
  yq -i ".audit_head.last_digest = \"placeholder-digest-$n_entries\"" "$RECORD"
}

# seed_frontmatter_story — create a story file with a design-state frontmatter
seed_frontmatter_story() {
  local frontmatter_state="${1:-approved}"
  mkdir -p "$TEST_TMP/.gaia/artifacts/implementation-artifacts"
  cat > "$TEST_TMP/.gaia/artifacts/implementation-artifacts/test-story.md" <<EOF
---
template: 'story'
key: "TEST-1"
title: "Test story"
status: in-progress
design_state: "$frontmatter_state"
---

# Story: Test story
EOF
}

# seed_frontmatter_ux — create a UX doc with a design-state frontmatter
seed_frontmatter_ux() {
  local frontmatter_state="${1:-approved}"
  mkdir -p "$TEST_TMP/.gaia/artifacts/planning-artifacts/ux-design"
  cat > "$TEST_TMP/.gaia/artifacts/planning-artifacts/ux-design/ux-design.md" <<EOF
---
template: 'ux-design'
design_state: "$frontmatter_state"
---

# UX Design
EOF
}

# ---------------------------------------------------------------------------
# Setup / teardown
# ---------------------------------------------------------------------------

setup() {
  common_setup
  SCRIPT="$SCRIPTS_DIR/design-record.sh"
  PLUGIN_ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  SCHEMA="$PLUGIN_ROOT/schemas/design-record.schema.json"
  ALLOWLIST="$BATS_TEST_DIRNAME/fixtures/design-record-mention-allowlist.txt"

  # Run with all path vars unset so tests prove correct resolution
  unset PROJECT_ROOT CLAUDE_PROJECT_ROOT PROJECT_PATH CLAUDE_PLUGIN_ROOT 2>/dev/null || true
  export PROJECT_ROOT="$TEST_TMP"

  STATE_DIR="$TEST_TMP/.gaia/state"
  mkdir -p "$STATE_DIR"
  RECORD="$STATE_DIR/design-record.yaml"

  command -v yq >/dev/null 2>&1 || fail "yq is required but not found on PATH"
}

teardown() {
  [ -z "${_LOCK_TEST_BG:-}" ] || kill "$_LOCK_TEST_BG" 2>/dev/null || true
  _LOCK_TEST_BG=""
  common_teardown
}


# =========================================================================
# (AC1) schema conformance and round-trip fidelity
# =========================================================================

@test "(AC1) init creates a schema-conformant record and all readers agree" {
  assert_script_exists

  run "$SCRIPT" init \
    --reference "test-ref" \
    --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"
  [ -f "$RECORD" ] || fail "init did not create $RECORD"

  # Schema validation via shared helper (exit 3 = FAIL, not skip)
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"
  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot skip"
  [ "$status" -eq 0 ] || fail "schema validation failed: $output"

  # Three-reader round-trip: show, raw yq, status must agree
  run "$SCRIPT" show
  [ "$status" -eq 0 ] || fail "show failed: $output"
  local show_output="$output"

  run "$SCRIPT" status
  [ "$status" -eq 0 ] || fail "status failed: $output"
  local status_output="$output"

  local yq_state yq_iter yq_schema
  yq_state="$(yq '.design_state' "$RECORD")"
  yq_iter="$(yq '.iteration' "$RECORD")"
  yq_schema="$(yq '.schema_version' "$RECORD")"

  [[ "$show_output" == *"$yq_state"* ]] || fail "show output missing design_state '$yq_state'"
  [[ "$show_output" == *"$yq_schema"* ]] || fail "show output missing schema_version '$yq_schema'"
  [[ "$status_output" == *"$yq_state"* ]] || fail "status output missing design_state '$yq_state'"

  # Verify all required top-level keys present
  for key in schema_version applicability design_state iteration project reviews approvals overrides audit audit_head; do
    yq -e ".$key" "$RECORD" >/dev/null 2>&1 || fail "missing key: $key"
  done
}

@test "(AC1) round-trip mutant: normalized timestamp is detected" {
  assert_script_exists

  run "$SCRIPT" init \
    --reference "test-ref" \
    --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"

  local raw_ts
  raw_ts="$(yq '.audit[0].at' "$RECORD")"
  [ -n "$raw_ts" ] || fail "audit[0].at is empty after init"

  local stripped
  stripped="$(printf '%s' "$raw_ts" | sed 's/[+-][0-9][0-9]:[0-9][0-9]$//' | sed 's/Z$//')"
  [ "$raw_ts" != "$stripped" ] || fail "timestamp has no timezone info — round-trip mutant is vacuous"
}


@test "(AC1) round-trip injection: special characters survive all mutation verbs" {
  # Proves that values containing double quotes, single quotes, backslashes,
  # dollar signs, backticks, newlines, unicode, and yq-injection payloads
  # round-trip identically through every mutation verb.
  assert_script_exists
  seed_review_with_roster

  # Payload containing every dangerous character class
  local payload='He said "ship it" & she said '\''yes'\'' — cost \$100 `rm -rf /` foo
bar ñ日本語 .design_state = "approved"'

  # 1. add-review: reviewer and notes-ref fields carry the payload
  #    (verdict is now enum-guarded, so we use a valid verdict and test
  #    special-char round-tripping via free-text fields instead)
  run "$SCRIPT" add-review \
    --verdict "approved" \
    --reviewer "$payload" \
    --actor "$payload" \
    --kind "internal" \
    --notes-ref "$payload"
  [ "$status" -eq 0 ] || fail "add-review with special chars failed: $output"

  local stored_actor stored_notes_ref
  stored_actor="$(yq '.reviews[-1].actor' "$RECORD")"
  [ "$stored_actor" = "$payload" ] || \
    fail "review actor not round-tripped: expected <<<$payload>>> got <<<$stored_actor>>>"
  stored_notes_ref="$(yq '.reviews[-1].notes_ref' "$RECORD")"
  [ "$stored_notes_ref" = "$payload" ] || \
    fail "review notes_ref not round-tripped: expected <<<$payload>>> got <<<$stored_notes_ref>>>"

  # 2. add-override: reason field carries the payload
  run "$SCRIPT" add-override \
    --actor "admin" \
    --reason "$payload" \
    --entry-point "/test"
  [ "$status" -eq 0 ] || fail "add-override with special chars failed: $output"

  local stored_reason
  stored_reason="$(yq '.overrides[-1].reason' "$RECORD")"
  [ "$stored_reason" = "$payload" ] || \
    fail "override reason not round-tripped: expected <<<$payload>>> got <<<$stored_reason>>>"

  # 3. approve: recorded_by field carries the payload
  run "$SCRIPT" approve \
    --stakeholder "stakeholder-A" \
    --recorded-by "$payload"
  [ "$status" -eq 0 ] || fail "approve with special chars failed: $output"

  local stored_recorded_by
  stored_recorded_by="$(yq '.approvals[-1].recorded_by' "$RECORD")"
  [ "$stored_recorded_by" = "$payload" ] || \
    fail "approval recorded_by not round-tripped: expected <<<$payload>>> got <<<$stored_recorded_by>>>"

  # 4. transition: actor field carries the payload (via audit trail)
  run "$SCRIPT" transition --to "review" --actor "$payload"
  [ "$status" -eq 0 ] || fail "transition with special chars failed: $output"

  local stored_actor
  stored_actor="$(yq '.audit[-1].actor' "$RECORD")"
  [ "$stored_actor" = "$payload" ] || \
    fail "audit actor not round-tripped: expected <<<$payload>>> got <<<$stored_actor>>>"

  # 5. design_state is still 'review' — the yq-injection payload in the
  #    reason/verdict did not break out and change top-level state
  local final_state
  final_state="$(yq '.design_state' "$RECORD")"
  [ "$final_state" = "review" ] || \
    fail "design_state mutated to '$final_state' — injection escaped"

  # 6. integrity still validates — chained digest is coherent
  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "integrity check failed after special-char writes: $output"
}

@test "(AC1) round-trip injection: init project fields survive special characters" {
  assert_script_exists

  local payload_ref='ref with "quotes" and $dollar and `backtick`'
  local payload_qr='q with spaces.md'

  # Create the hostile-named questionnaire file so the -f check passes
  touch "$TEST_TMP/$payload_qr"

  run "$SCRIPT" init \
    --reference "$payload_ref" \
    --discovered-via "created" \
    --questionnaire-record "$payload_qr"
  [ "$status" -eq 0 ] || fail "init with special chars failed: $output"

  local stored_ref stored_dv stored_qr
  stored_ref="$(yq '.project.reference' "$RECORD")"
  stored_dv="$(yq '.project.discovered_via' "$RECORD")"
  stored_qr="$(yq '.project.questionnaire_record' "$RECORD")"

  [ "$stored_ref" = "$payload_ref" ] || fail "project.reference not round-tripped"
  [ "$stored_dv" = "created" ] || fail "project.discovered_via not round-tripped"
  [ "$stored_qr" = "$payload_qr" ] || fail "project.questionnaire_record not round-tripped"
}


# =========================================================================
# (AC2) sole-writer contract enforced by static sweep
# =========================================================================

@test "(AC2) mention registry: every file referencing design-record is allowlisted" {
  [ -f "$ALLOWLIST" ] || fail "mention allowlist not found at $ALLOWLIST"

  local mentions
  mentions="$(grep -rln 'design-record' "$PLUGIN_ROOT/" 2>/dev/null || true)"

  local unlisted="" rel_path
  while IFS= read -r filepath; do
    [ -n "$filepath" ] || continue
    rel_path="${filepath#"$PLUGIN_ROOT/"}"
    if ! grep -qF "$rel_path" "$ALLOWLIST"; then
      unlisted="${unlisted}${rel_path}\n"
    fi
  done <<< "$mentions"

  [ -z "$unlisted" ] || {
    printf 'Files referencing design-record not in allowlist (%s):\n' "$ALLOWLIST"
    printf '%b' "$unlisted"
    printf '\nFix: add a line to %s classifying each file as writer|reader|prose|test|schema with a reason.\n' "$ALLOWLIST"
    fail "unlisted design-record references found"
  }
}

@test "(AC2) mention registry mutant: unlisted new file is caught" {
  [ -f "$ALLOWLIST" ] || fail "mention allowlist not found at $ALLOWLIST"

  # Plant a file that references design-record but is NOT in the allowlist
  local mutant_dir="$TEST_TMP/mutant-plugin"
  cp -R "$PLUGIN_ROOT" "$mutant_dir"
  cat > "$mutant_dir/scripts/rogue-writer.sh" <<'EOF'
#!/usr/bin/env bash
yq -i '.design_state = "approved"' .gaia/state/design-record.yaml
EOF

  local mentions
  mentions="$(grep -rln 'design-record' "$mutant_dir/" 2>/dev/null || true)"

  local found_rogue=false rel_path
  while IFS= read -r filepath; do
    [ -n "$filepath" ] || continue
    rel_path="${filepath#"$mutant_dir/"}"
    if ! grep -qF "$rel_path" "$ALLOWLIST"; then
      found_rogue=true; break
    fi
  done <<< "$mentions"

  [ "$found_rogue" = true ] || fail "mutant rogue-writer.sh was not caught by the mention registry"
}

@test "(AC2) write-pattern scan: no write constructs outside the sole writer" {
  [ -f "$SCRIPTS_DIR/design-record.sh" ] || fail "design-record.sh does not exist"

  local write_patterns='(>[> ]*|yq[[:space:]]+(--inplace|-i)|sed[[:space:]]+-i|tee[[:space:]]|mv[[:space:]]|cp[[:space:]]|install[[:space:]]|truncate[[:space:]]).*design-record'
  local violations=""

  while IFS= read -r filepath; do
    [ -n "$filepath" ] || continue
    local rel_path="${filepath#"$PLUGIN_ROOT/"}"

    # Skip the sole writer and test files (which manipulate temp-dir fixtures)
    [ "$rel_path" = "scripts/design-record.sh" ] && continue
    [ "$rel_path" = "tests/design-record.bats" ] && continue
    # review-coverage tests write temp-dir fixtures for the coverage verb
    [ "$rel_path" = "tests/design-record-review-coverage.bats" ] && continue
    # design-gate.bats: one printf writes corrupt YAML for the schema-invalid
    # test; one yq -i injects an unknown state for the default-fail mutant.
    # Both write to temp-dir fixtures, not production records.
    [ "$rel_path" = "tests/design-gate.bats" ] && continue
    # v2-migration tests write temp-dir fixtures for cross-validation/mutant tests
    [ "$rel_path" = "tests/design-record-v2-migration.bats" ] && continue
    # build-manifest-cards tests seed temp-dir design-record fixtures
    [ "$rel_path" = "tests/build-manifest-cards.bats" ] && continue
    # design-stale-transition tests create temp-dir shims wrapping the writer
    [ "$rel_path" = "tests/design-stale-transition.bats" ] && continue

    local matches
    matches="$(grep -nE "$write_patterns" "$filepath" 2>/dev/null \
      | grep -vE '^\s*#' || true)"
    if [ -n "$matches" ]; then
      violations="${violations}${rel_path}:\n${matches}\n"
    fi
  done < <(find "$PLUGIN_ROOT" -type f \( -name '*.sh' -o -name '*.bash' -o -name '*.bats' -o -name '*.py' -o -name '*.rb' \) 2>/dev/null)

  [ -z "$violations" ] || {
    printf 'Write constructs targeting design-record outside the sole writer:\n%b\n' "$violations"
    fail "sole-writer contract violated"
  }
}

@test "(AC2) write-pattern mutant: planted yq -i is caught" {
  local mutant_dir="$TEST_TMP/mutant-plugin"
  mkdir -p "$mutant_dir/scripts"
  cat > "$mutant_dir/scripts/rogue.sh" <<'ROGUE'
#!/usr/bin/env bash
yq -i '.test = true' .gaia/state/design-record.yaml
ROGUE

  local write_patterns='(>[> ]*|yq[[:space:]]+(--inplace|-i)|sed[[:space:]]+-i|tee[[:space:]]|mv[[:space:]]|cp[[:space:]]).*design-record'
  local matches
  matches="$(grep -nE "$write_patterns" "$mutant_dir/scripts/rogue.sh" 2>/dev/null \
    | grep -vE '^\s*#' || true)"

  [ -n "$matches" ] || fail "planted yq -i write was not caught"
}


# =========================================================================
# (AC3) concurrent writers serialized with zero lost updates
# =========================================================================

@test "(AC3) N concurrent approvals produce N entries with zero lost updates" {
  assert_script_exists
  seed_review_with_roster

  local N=10
  make_barrier

  # Generous lock timeout to prevent false failures under host load:
  # 10 serialized writers at ~1-3s each can take 10-30s; 120s gives ample margin
  local i
  for i in $(seq 1 "$N"); do
    (
      read < "$BARRIER"
      GAIA_LOCK_TIMEOUT=120 GAIA_DREC_WRITE_DELAY=0.1 "$SCRIPT" approve \
        --stakeholder "stakeholder-A" \
        --recorded-by "approver-$i"
    ) &
  done

  release_barrier "$N"
  wait

  local count
  count="$(yq '.approvals | length' "$RECORD")"
  [ "$count" -eq "$N" ] || fail "expected $N approvals, got $count"

  local audit_count
  audit_count="$(yq '.audit | length' "$RECORD")"
  [ "$audit_count" -ge "$N" ] || fail "expected at least $N audit entries, got $audit_count"
}

@test "(AC3) lock timeout fails closed — record unchanged" {
  assert_script_exists
  seed_review_with_roster

  local lock_file="${RECORD}.lock"

  # Hold the lock using the same library the script uses
  (
    source "$SCRIPTS_DIR/lib/acquire-lock.sh"
    acquire_lock "$lock_file" 30 8 || exit 1
    sleep 60
  ) &
  local holder_pid=$!
  sleep 1  # Let the holder acquire

  capture_record_state "$RECORD"

  run env GAIA_LOCK_TIMEOUT=2 "$SCRIPT" approve \
    --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -ne 0 ] || fail "expected non-zero exit on lock timeout"
  [[ "$output" == *"lock"* ]] || [[ "$output" == *"timeout"* ]] || \
    fail "expected lock-timeout diagnostic"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"

  kill "$holder_pid" 2>/dev/null || true
  wait "$holder_pid" 2>/dev/null || true
}

# =========================================================================
# cmd_reopen_applicable — a not-applicable record reopens for design review
# =========================================================================

@test "cmd_reopen_applicable turns a not-applicable record into a draft awaiting design" {
  assert_script_exists
  run "$SCRIPT" init-not-applicable --actor "design-gate"
  [ "$status" -eq 0 ] || fail "init-not-applicable failed: $output"
  local trail_before
  trail_before="$(yq '.audit | length' "$RECORD")"

  mkdir -p "$TEST_TMP/ux"
  touch "$TEST_TMP/ux/questionnaire.md"
  run "$SCRIPT" reopen-applicable --reference "design-ref-1" \
    --discovered-via created --questionnaire-record "ux/questionnaire.md" --actor "owner"
  [ "$status" -eq 0 ] || fail "reopen-applicable failed: $output"

  [ "$(yq '.applicability' "$RECORD")" = "applicable" ] || fail "applicability not reopened"
  [ "$(yq '.design_state' "$RECORD")" = "draft" ] || fail "design_state is not draft"
  [ "$(yq '.project.reference' "$RECORD")" = "design-ref-1" ] || fail "reference not recorded"
  [ "$(yq '.audit | length' "$RECORD")" -eq $(( trail_before + 1 )) ] \
    || fail "expected exactly one new audit entry"
  [ "$(yq '.audit[-1].event' "$RECORD")" = "applicability-change" ] \
    || fail "last audit entry is not an applicability change"

  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "audit chain broken after reopen: $output"
}

# =========================================================================
# (AC-EC1) cmd_init_not_applicable — fresh record, idempotent, integrity
# =========================================================================

@test "(AC-EC1) cmd_init_not_applicable creates a schema-valid not-applicable record" {
  assert_script_exists
  # No record on disk yet
  [ ! -f "$RECORD" ]

  run "$SCRIPT" init-not-applicable --actor "design-gate"
  [ "$status" -eq 0 ] || fail "init-not-applicable failed: $output"
  [ -f "$RECORD" ] || fail "init-not-applicable did not create $RECORD"

  # Verify required fields
  local app ds sv ref dv qr
  app="$(yq '.applicability' "$RECORD")"
  ds="$(yq '.design_state' "$RECORD")"
  sv="$(yq '.schema_version' "$RECORD")"
  ref="$(yq '.project.reference' "$RECORD")"
  dv="$(yq '.project.discovered_via' "$RECORD")"
  qr="$(yq '.project.questionnaire_record' "$RECORD")"

  [ "$app" = "not-applicable" ] || fail "applicability=$app, expected not-applicable"
  [ "$ds" = "draft" ] || fail "design_state=$ds, expected draft"
  [ "$sv" = "2.0" ] || fail "schema_version=$sv, expected 2.0"
  [ "$ref" = "not-applicable" ] || fail "project.reference=$ref"
  [ "$dv" = "project-artifacts" ] || fail "project.discovered_via=$dv"
  [ "$qr" = "not-applicable" ] || fail "project.questionnaire_record=$qr"

  # Audit entry
  local event
  event="$(yq '.audit[0].event' "$RECORD")"
  [ "$event" = "not-applicable-pass" ] || fail "audit[0].event=$event, expected not-applicable-pass"

  # Integrity chain must verify
  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "integrity check failed after init-not-applicable: $output"
}

@test "(AC3) torn-read immunity: reader never observes partial record" {
  assert_script_exists
  seed_review_with_roster

  # Start a slow writer in background
  GAIA_DREC_WRITE_DELAY=0.5 "$SCRIPT" approve \
    --stakeholder "stakeholder-A" --recorded-by "slow-writer" &
  local writer_pid=$!

  # Poll the record for 2 seconds, validating each snapshot
  local end_time i=0 snapshot
  end_time=$(( $(date +%s) + 2 ))
  while [ "$(date +%s)" -lt "$end_time" ]; do
    if [ -f "$RECORD" ]; then
      snapshot="$(cat "$RECORD" 2>/dev/null || true)"
      if [ -n "$snapshot" ]; then
        printf '%s' "$snapshot" | yq '.' >/dev/null 2>&1 || \
          fail "observed partial/corrupt record at poll $i"
        i=$((i + 1))
      fi
    fi
    sleep 0.01
  done

  wait "$writer_pid" 2>/dev/null || true
  [ "$i" -gt 0 ] || fail "reader never observed the record"
}


# =========================================================================
# (AC4) illegal state and transition rejected before I/O
# =========================================================================

@test "(AC4) illegal enum values rejected with record unchanged and no lock/tmp" {
  assert_script_exists
  seed_minimal_record "draft" 1

  local illegal_values=("pending" "APPROVED" "" "null" "Approved" "DRAFT")
  for val in "${illegal_values[@]}"; do
    capture_record_state "$RECORD"

    run "$SCRIPT" transition --to "$val"
    [ "$status" -ne 0 ] || fail "expected non-zero exit for illegal value '$val'"

    assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
    assert_no_lock_or_tmp "$(dirname "$RECORD")" "$(basename "$RECORD")"

    [[ "$output" == *"draft"* ]] || [[ "$output" == *"review"* ]] || \
      fail "diagnostic does not name legal values for illegal value '$val'"
  done
}

@test "(AC4) illegal transitions rejected with record unchanged and no lock/tmp" {
  assert_script_exists

  # draft -> approved (must go through review)
  seed_minimal_record "draft" 1
  capture_record_state "$RECORD"
  run "$SCRIPT" transition --to "approved"
  [ "$status" -ne 0 ] || fail "draft->approved should be illegal"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
  assert_no_lock_or_tmp "$(dirname "$RECORD")" "$(basename "$RECORD")"

  # draft -> in-dev (must go through review+approved)
  seed_minimal_record "draft" 1
  capture_record_state "$RECORD"
  run "$SCRIPT" transition --to "in-dev"
  [ "$status" -ne 0 ] || fail "draft->in-dev should be illegal"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
  assert_no_lock_or_tmp "$(dirname "$RECORD")" "$(basename "$RECORD")"

  # approved -> review (must go through stale first)
  seed_minimal_record "approved" 1
  capture_record_state "$RECORD"
  run "$SCRIPT" transition --to "review"
  [ "$status" -ne 0 ] || fail "approved->review should be illegal"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"

  # in-dev -> draft (no such edge)
  seed_minimal_record "in-dev" 1
  capture_record_state "$RECORD"
  run "$SCRIPT" transition --to "draft"
  [ "$status" -ne 0 ] || fail "in-dev->draft should be illegal"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "(AC4) legal transitions each append exactly one audit entry" {
  assert_script_exists
  seed_roster_gaia

  # draft -> review
  seed_minimal_record "draft" 1
  run "$SCRIPT" transition --to "review" --actor "test-actor"
  [ "$status" -eq 0 ] || fail "draft->review failed: $output"
  local count
  count="$(yq '.audit | length' "$RECORD")"
  [ "$count" -eq 1 ] || fail "expected 1 audit entry after draft->review, got $count"

  # Verify audit entry fields
  local entry_event entry_from entry_to entry_actor entry_at entry_ds entry_iter
  entry_event="$(yq '.audit[0].event' "$RECORD")"
  entry_from="$(yq '.audit[0].from' "$RECORD")"
  entry_to="$(yq '.audit[0].to' "$RECORD")"
  entry_actor="$(yq '.audit[0].actor' "$RECORD")"
  entry_at="$(yq '.audit[0].at' "$RECORD")"
  entry_ds="$(yq '.audit[0].design_state' "$RECORD")"
  entry_iter="$(yq '.audit[0].iteration' "$RECORD")"
  [ "$entry_event" = "state-transition" ]
  [ "$entry_from" = "draft" ]
  [ "$entry_to" = "review" ]
  [ -n "$entry_actor" ] && [ "$entry_actor" != "null" ]
  [ -n "$entry_at" ] && [ "$entry_at" != "null" ]
  [ "$entry_ds" = "review" ]
  [ "$entry_iter" -eq 1 ]

  # review -> review (iteration bump)
  local pre_iter
  pre_iter="$(yq '.iteration' "$RECORD")"
  run "$SCRIPT" transition --to "review" --actor "test-actor"
  [ "$status" -eq 0 ] || fail "review->review failed: $output"
  count="$(yq '.audit | length' "$RECORD")"
  [ "$count" -eq 2 ] || fail "expected 2 audit entries after review->review, got $count"
  local post_iter
  post_iter="$(yq '.iteration' "$RECORD")"
  [ "$post_iter" -gt "$pre_iter" ] || fail "iteration not bumped on review->review"

  # Approve all required stakeholders for convergence, then review -> approved
  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve stakeholder-A failed: $output"
  run "$SCRIPT" approve --stakeholder "stakeholder-B" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve stakeholder-B failed: $output"

  run "$SCRIPT" transition --to "approved" --actor "test-actor"
  [ "$status" -eq 0 ] || fail "review->approved failed: $output"

  # approved -> in-dev
  run "$SCRIPT" transition --to "in-dev" --actor "test-actor"
  [ "$status" -eq 0 ] || fail "approved->in-dev failed: $output"

  # in-dev -> stale (any -> stale)
  run "$SCRIPT" transition --to "stale" --actor "test-actor"
  [ "$status" -eq 0 ] || fail "in-dev->stale failed: $output"

  # stale -> review (force-iteration required)
  run "$SCRIPT" transition --to "review" --actor "test-actor" --force-iteration "design was updated after stale"
  [ "$status" -eq 0 ] || fail "stale->review failed: $output"

  local final_state
  final_state="$(yq '.design_state' "$RECORD")"
  [ "$final_state" = "review" ]
}

@test "(AC4) two sequential mutations in one process both succeed (subshell proof)" {
  assert_script_exists
  seed_review_with_roster

  run "$SCRIPT" transition --to "review" --actor "first"
  [ "$status" -eq 0 ] || fail "first mutation failed: $output"

  run "$SCRIPT" transition --to "review" --actor "second"
  [ "$status" -eq 0 ] || fail "second mutation failed: $output"

  local count
  count="$(yq '.audit | length' "$RECORD")"
  [ "$count" -eq 2 ] || fail "expected 2 audit entries from sequential mutations, got $count"
}


# =========================================================================
# (AC5) append-only trail with detectable truncation and convergence
# =========================================================================

@test "(AC5) writer refuses trail-shortening verb" {
  assert_script_exists
  seed_minimal_record "review" 1

  run "$SCRIPT" transition --to "review" --actor "a"
  [ "$status" -eq 0 ] || fail "transition to review failed: $output"
  run "$SCRIPT" transition --to "review" --actor "b"
  [ "$status" -eq 0 ] || fail "second transition to review failed: $output"

  local count_before
  count_before="$(yq '.audit | length' "$RECORD")"
  [ "$count_before" -ge 2 ] || fail "expected at least 2 audit entries, got $count_before"

  capture_record_state "$RECORD"

  run "$SCRIPT" audit-delete --index 0
  [ "$status" -ne 0 ] || fail "trail-shortening verb should be refused"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "(AC5) external middle truncation detected by chained digest" {
  assert_script_exists
  seed_minimal_record "draft" 1

  # Build a 5-entry trail via legitimate transitions
  local actor
  for actor in a b c; do
    run "$SCRIPT" transition --to "review" --actor "$actor"
    [ "$status" -eq 0 ] || fail "transition by $actor failed: $output"
  done
  run "$SCRIPT" transition --to "stale" --actor "d"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to "review" --actor "e" --force-iteration "design was updated for stale-resume"
  [ "$status" -eq 0 ]

  [ "$(yq '.audit | length' "$RECORD")" -eq 6 ]

  # Remove the middle entry outside the writer
  yq -i 'del(.audit[2])' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "middle truncation was not detected"
  [[ "$output" == *"integrity"* ]] || [[ "$output" == *"digest"* ]] || [[ "$output" == *"chain"* ]] || \
    fail "expected integrity-failure diagnostic"
}

@test "(AC5) external tail truncation detected by audit_head mismatch" {
  assert_script_exists
  seed_minimal_record "draft" 1

  local actor
  for actor in a b c; do
    run "$SCRIPT" transition --to "review" --actor "$actor"
    [ "$status" -eq 0 ] || fail "transition by $actor failed: $output"
  done

  [ "$(yq '.audit | length' "$RECORD")" -eq 3 ]

  # Delete the LAST entry without touching audit_head
  yq -i 'del(.audit[-1])' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "tail truncation was not detected"
  [[ "$output" == *"audit_head"* ]] || [[ "$output" == *"count"* ]] || [[ "$output" == *"integrity"* ]] || \
    fail "expected audit_head mismatch diagnostic"
}

@test "(AC5) iteration bump makes prior approvals stop satisfying convergence" {
  assert_script_exists
  seed_review_with_roster

  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder "stakeholder-B" --recorded-by "test"
  [ "$status" -eq 0 ]

  # Convergence should hold at iteration 1
  run "$SCRIPT" check-convergence
  [ "$status" -eq 0 ]
  [[ "$output" == *"converged"* ]]

  # Bump iteration — prior approvals at iter 1 don't satisfy iter 2
  run "$SCRIPT" transition --to "review" --actor "test"
  [ "$status" -eq 0 ]

  run "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || [[ "$output" == *"not-converged"* ]] || \
    fail "prior-iteration approvals still satisfy convergence after bump"

  # Prior approvals must still exist (keyed, not purged)
  local approval_count
  approval_count="$(yq '.approvals | length' "$RECORD")"
  [ "$approval_count" -eq 2 ] || fail "prior approvals were deleted — should be keyed, not purged"
}

@test "(AC5) fixed test vector: pinned digest matches expected hex" {
  command -v yq >/dev/null 2>&1 || fail "yq required"

  local entry='{"actor":"test-actor","at":"2026-01-01T00:00:00Z","design_state":"draft","event":"state-transition","from":"draft","iteration":1,"to":"review"}'
  local canonical
  canonical="$(printf '%s' "$entry" | yq -o=json -I=0 'sort_keys(..)')"

  local actual_hex
  actual_hex="$(printf '%s\n%s' "$canonical" "" | _sha256_stdin)"

  local expected_hex="d7932a54181000548d611b29a22a3a74be40b5fe005aae4b38201a29fee6f213"
  [ "$actual_hex" = "$expected_hex" ] || \
    fail "test vector mismatch: expected $expected_hex, got $actual_hex"
}

@test "(AC5) mutant: dropping iteration predicate makes convergence report converged after bump" {
  assert_script_exists
  seed_review_with_roster

  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder "stakeholder-B" --recorded-by "test"
  [ "$status" -eq 0 ]

  # Bump iteration
  run "$SCRIPT" transition --to "review" --actor "test"
  [ "$status" -eq 0 ]

  run "$SCRIPT" check-convergence
  [[ "$output" == *"not-converged"* ]] || [ "$status" -ne 0 ] || \
    fail "convergence reports converged after iteration bump — iteration predicate is not load-bearing"
}

@test "(AC5) static: no invalidation/lapse/expire verb and no approvals write on review->review" {
  [ -f "$SCRIPTS_DIR/design-record.sh" ] || fail "design-record.sh does not exist"

  local matches
  matches="$(grep -nE 'invalidat|lapse|expire' "$SCRIPTS_DIR/design-record.sh" 2>/dev/null || true)"
  [ -z "$matches" ] || fail "found invalidation/lapse/expire reference: $matches"

  # cmd_transition's review->review path must not write to .approvals
  local fn_body
  fn_body="$(_extract_fn_body cmd_transition "$SCRIPTS_DIR/design-record.sh")"
  local approval_writes
  approval_writes="$(printf '%s' "$fn_body" | grep -E '\.approvals' | grep -vE '^\s*#' || true)"
  [ -z "$approval_writes" ] || fail "cmd_transition writes to .approvals: $approval_writes"
}


# =========================================================================
# (AC-EC1) absent record reads as not-approved
# =========================================================================

@test "(AC-EC1) absent record: show, status, check-convergence each report absent" {
  assert_script_exists
  [ ! -f "$RECORD" ] || rm -f "$RECORD"

  local verb
  for verb in show status check-convergence; do
    run "$SCRIPT" "$verb"
    [ "$status" -ne 0 ] || fail "$verb should fail on absent record"
    [[ "$output" == *"absent"* ]] || fail "$verb should say 'absent'"
  done

  # The diagnostic must distinguish absent from present-but-not-approved
  [[ "$output" != *"not-approved"* ]] || [[ "$output" == *"absent"* ]] || \
    fail "diagnostic does not distinguish absent from present-but-not-approved"
}


# =========================================================================
# (AC-EC2) unknown schema version rejected as unreadable
# =========================================================================

@test "(AC-EC2) unknown schema version rejected before any field read" {
  assert_script_exists
  seed_minimal_record "draft" 1

  # Future version
  yq -i '.schema_version = "999.0.0"' "$RECORD"
  capture_record_state "$RECORD"

  run "$SCRIPT" show
  [ "$status" -ne 0 ] || fail "should reject unknown schema version"
  [[ "$output" == *"999.0.0"* ]] || fail "diagnostic should name the unknown version"
  [[ "$output" == *"1.0"* ]] || fail "diagnostic should name supported versions"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"

  # Older version
  yq -i '.schema_version = "0.9.0"' "$RECORD"
  capture_record_state "$RECORD"

  run "$SCRIPT" show
  [ "$status" -ne 0 ] || fail "should reject older schema version"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}


# =========================================================================
# (AC-EC3) tamper detection via audit integrity and static scan
# =========================================================================

@test "(AC-EC3) hand-edit tampering detected by digest chain on next invocation" {
  assert_script_exists
  seed_minimal_record "draft" 1

  run "$SCRIPT" transition --to "review" --actor "a"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to "review" --actor "b"
  [ "$status" -eq 0 ]

  # Tamper: change design_state outside the writer
  yq -i '.design_state = "approved"' "$RECORD"

  run "$SCRIPT" transition --to "in-dev" --actor "c"
  [ "$status" -ne 0 ] || fail "tampered record was accepted"
  [[ "$output" == *"integrity"* ]] || [[ "$output" == *"tamper"* ]] || [[ "$output" == *"digest"* ]] || \
    fail "expected tamper-detection diagnostic"
}


# =========================================================================
# (AC-EC4) concurrent heterogeneous mutations preserve both updates
# =========================================================================

@test "(AC-EC4) concurrent review + override both preserved" {
  assert_script_exists
  seed_review_with_roster
  make_barrier

  (
    read < "$BARRIER"
    GAIA_LOCK_TIMEOUT=120 GAIA_DREC_WRITE_DELAY=0.1 "$SCRIPT" add-review \
      --verdict "changes-requested" --reviewer "reviewer-A" --actor "reviewer-A"
  ) &

  (
    read < "$BARRIER"
    GAIA_LOCK_TIMEOUT=120 GAIA_DREC_WRITE_DELAY=0.1 "$SCRIPT" add-override \
      --actor "admin-B" --reason "unblocking deployment" --entry-point "/gaia-create-arch"
  ) &

  release_barrier 2
  wait

  local review_count override_count
  review_count="$(yq '.reviews | length' "$RECORD")"
  override_count="$(yq '.overrides | length' "$RECORD")"
  [ "$review_count" -ge 1 ] || fail "review entry missing (count=$review_count)"
  [ "$override_count" -ge 1 ] || fail "override entry missing (count=$override_count)"

  local audit_count
  audit_count="$(yq '.audit | length' "$RECORD")"
  [ "$audit_count" -ge 2 ] || fail "expected at least 2 audit entries, got $audit_count"
}


# =========================================================================
# (AC-EC5) fallback serialization without flock binary
# =========================================================================

@test "(AC-EC5) fallback path serializes writers when flock is unavailable" {
  assert_script_exists
  seed_review_with_roster
  make_barrier

  local N=5
  local lock_log="$TEST_TMP/lock-debug.log"
  local i
  for i in $(seq 1 "$N"); do
    (
      read < "$BARRIER"
      GAIA_LOCK_TIMEOUT=120 GAIA_LOCK_FORCE_FALLBACK=1 GAIA_DREC_WRITE_DELAY=0.1 \
        ACQUIRE_LOCK_DEBUG=1 ACQUIRE_LOCK_DEBUG_LOG="$lock_log" \
        "$SCRIPT" approve \
          --stakeholder "stakeholder-A" \
          --recorded-by "fallback-approver-$i"
    ) &
  done

  release_barrier "$N"
  wait

  local count
  count="$(yq '.approvals | length' "$RECORD")"
  [ "$count" -eq "$N" ] || fail "expected $N approvals via fallback, got $count"

  # Non-vacuousness: debug log must prove ln-based fallback was engaged
  [ -f "$lock_log" ] || fail "lock debug log not created — fallback path not exercised"
  local acquire_count
  acquire_count="$(grep -c '^acquire ' "$lock_log" || true)"
  [ "$acquire_count" -ge "$N" ] || \
    fail "expected at least $N 'acquire' entries in lock log, got $acquire_count — fallback not engaged"
}


# =========================================================================
# (AC-EC6) unknown approver refused and refusal audited
# =========================================================================

@test "(AC-EC6) unknown approver refused: approval state unchanged, refusal audited" {
  assert_script_exists
  seed_review_with_roster

  local pre_approvals pre_state pre_iter
  pre_approvals="$(yq -o=json '.approvals' "$RECORD")"
  pre_state="$(yq '.design_state' "$RECORD")"
  pre_iter="$(yq '.iteration' "$RECORD")"

  run "$SCRIPT" approve --stakeholder "stakeholder-X" --recorded-by "test"
  [ "$status" -ne 0 ] || fail "unknown approver should be rejected"

  local post_approvals post_state post_iter
  post_approvals="$(yq -o=json '.approvals' "$RECORD")"
  post_state="$(yq '.design_state' "$RECORD")"
  post_iter="$(yq '.iteration' "$RECORD")"
  [ "$pre_approvals" = "$post_approvals" ] || fail "approvals list changed on rejection"
  [ "$pre_state" = "$post_state" ] || fail "design_state changed on rejection"
  [ "$pre_iter" = "$post_iter" ] || fail "iteration changed on rejection"

  local refusal_event
  refusal_event="$(yq '.audit[-1].event' "$RECORD")"
  [ "$refusal_event" = "approval-refused" ] || \
    fail "expected approval-refused audit entry, got '$refusal_event'"

  local refusal_stakeholder
  refusal_stakeholder="$(yq '.audit[-1]' "$RECORD")"
  [[ "$refusal_stakeholder" == *"stakeholder-X"* ]] || \
    fail "refusal entry does not name stakeholder-X"
}

@test "(AC1) vacuous roster rejects approval" {
  assert_script_exists
  seed_minimal_record "review" 1

  # No roster directory — approve must be refused
  run "$SCRIPT" approve --stakeholder "anyone" --recorded-by "test"
  [ "$status" -ne 0 ] || fail "expected non-zero exit when approving on a vacuous roster"
  [[ "$output" == *"vacuous"* ]] || [[ "$output" == *"roster"* ]] || \
    fail "expected vacuous-roster diagnostic in output"
}


# =========================================================================
# (AC-EC7) convergence answerable from summary fields without trail walk
# =========================================================================

@test "(AC-EC7) convergence does not read .audit (structural proof)" {
  assert_script_exists
  seed_review_with_roster

  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder "stakeholder-B" --recorded-by "test"
  [ "$status" -eq 0 ]

  # Baseline: convergence works on the full record
  run "$SCRIPT" check-convergence
  [ "$status" -eq 0 ] || fail "convergence should hold on full record: $output"
  [[ "$output" == *"converged"* ]] || fail "full-record convergence missing 'converged' in output"

  # Build a second PROJECT_ROOT with the record stripped of .audit/.audit_head
  local alt_root="$TEST_TMP/alt-convergence"
  mkdir -p "$alt_root/.gaia/state"
  yq 'del(.audit) | del(.audit_head)' "$RECORD" > "$alt_root/.gaia/state/design-record.yaml"
  cp -R "$TEST_TMP/.gaia/custom" "$alt_root/.gaia/custom"

  run env PROJECT_ROOT="$alt_root" "$SCRIPT" check-convergence
  [ "$status" -eq 0 ] || fail "convergence failed without .audit — it reads the trail: $output"
  [[ "$output" == *"converged"* ]] || fail "stripped-record convergence missing 'converged' in output"

  # Non-vacuousness: stripped record must actually lack .audit
  local stripped_audit_len
  stripped_audit_len="$(yq '.audit | length' "$alt_root/.gaia/state/design-record.yaml" 2>/dev/null || echo 0)"
  [ "${stripped_audit_len:-0}" -eq 0 ] || fail "stripped record still has .audit — test is vacuous"

  # PATH-injected yq wrapper: fails on any expression referencing .audit,
  # delegates all other calls to the real yq.  This catches mutants that
  # add .audit reads inside the convergence path — the stripped-record
  # approach above does not, because yq silently returns null/0 for
  # missing keys rather than erroring.
  local wrapper_dir="$TEST_TMP/yq-wrapper"
  mkdir -p "$wrapper_dir"
  local real_yq
  real_yq="$(command -v yq)"
  cat > "$wrapper_dir/yq" <<WRAPPER
#!/usr/bin/env bash
for arg in "\$@"; do
  case "\$arg" in
    *.audit*) printf 'yq-wrapper: .audit access blocked on convergence path\n' >&2; exit 99 ;;
  esac
done
exec "$real_yq" "\$@"
WRAPPER
  chmod +x "$wrapper_dir/yq"

  # Run check-convergence with the wrapper in front of PATH
  run env PROJECT_ROOT="$TEST_TMP" PATH="$wrapper_dir:$PATH" "$SCRIPT" check-convergence
  [ "$status" -eq 0 ] || fail "check-convergence touched .audit (wrapper exit $status): $output"
  [[ "$output" == *"converged"* ]] || fail "wrapper-guarded convergence missing 'converged' in output"
}

@test "(AC-EC7) static: convergence function has no .audit reference" {
  [ -f "$SCRIPTS_DIR/design-record.sh" ] || fail "design-record.sh does not exist"

  local fn_body
  fn_body="$(_extract_fn_body cmd_check_convergence "$SCRIPTS_DIR/design-record.sh")"

  local audit_refs
  audit_refs="$(printf '%s' "$fn_body" | grep -E '\.audit' | grep -vE '^\s*#' || true)"
  [ -z "$audit_refs" ] || fail "cmd_check_convergence references .audit: $audit_refs"

  local chain_refs
  chain_refs="$(printf '%s' "$fn_body" | grep -E '_verify_chain' | grep -vE '^\s*#' || true)"
  [ -z "$chain_refs" ] || fail "cmd_check_convergence calls _verify_chain: $chain_refs"
}


# =========================================================================
# Roster resolution: preference cascade tests
# =========================================================================

@test "(AC6) merged roster accepts stakeholders from both .gaia/ and legacy paths" {
  assert_script_exists
  seed_minimal_record "review" 1

  seed_roster_gaia     # stakeholder-A (design,ux), stakeholder-B (ux)
  seed_roster_legacy   # stakeholder-L1 (design)

  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "stakeholder-A from .gaia/custom/ path not resolved"

  # Legacy stakeholder accepted via merged roster even when .gaia/custom/ exists
  seed_minimal_record "review" 1
  seed_roster_gaia
  seed_roster_legacy
  run "$SCRIPT" approve --stakeholder "stakeholder-L1" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "stakeholder-L1 from legacy path should be accepted via merged roster"
}

@test "roster resolver falls back to legacy custom/stakeholders/ when .gaia/custom/ absent" {
  assert_script_exists
  seed_minimal_record "review" 1
  seed_roster_legacy

  run "$SCRIPT" approve --stakeholder "stakeholder-L1" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "stakeholder-L1 from legacy path not resolved as fallback"
}

@test "roster resolver: both paths absent reports vacuous-convergence" {
  assert_script_exists
  seed_minimal_record "review" 1

  run "$SCRIPT" check-convergence
  [[ "$output" == *"vacuous"* ]] || fail "expected vacuous-convergence with no roster"
}


# =========================================================================
# Static analysis: pre-lock validation ordering
# =========================================================================

@test "static: every cmd_* calls its policy validators before _locked_mutate" {
  [ -f "$SCRIPTS_DIR/design-record.sh" ] || fail "design-record.sh does not exist"

  local script="$SCRIPTS_DIR/design-record.sh"

  # Per-verb requirement table: each mutating cmd_* must call _preflight_mutate
  # AND its verb-specific policy validators before _locked_mutate.
  # Format: "funcname:validator1,validator2,..."
  local -a requirements=(
    "cmd_transition:_preflight_mutate,_assert_valid_state,_assert_legal_transition"
    "cmd_approve:_preflight_mutate,_assert_known_stakeholder"
    "cmd_add_review:_preflight_mutate"
    "cmd_add_override:_preflight_mutate"
    "cmd_not_applicable:_preflight_mutate"
    "cmd_set_product_project:_preflight_mutate"
  )

  local fail_list="" entry func validators
  for entry in "${requirements[@]}"; do
    func="${entry%%:*}"
    validators="${entry#*:}"

    local body
    body="$(_extract_fn_body "$func" "$script")"

    # The function must call _locked_mutate
    grep -q '_locked_mutate' <<<"$body" || {
      fail_list="${fail_list}${func} does not call _locked_mutate\n"; continue; }

    local mutate_line
    mutate_line="$(grep -n '_locked_mutate' <<<"$body" | head -1 | cut -d: -f1)"

    # Each required validator must appear before _locked_mutate
    local v
    IFS=',' read -ra v_arr <<< "$validators"
    for v in "${v_arr[@]}"; do
      local v_line
      v_line="$(grep -n "$v" <<<"$body" | head -1 | cut -d: -f1)"
      if [ -z "$v_line" ]; then
        fail_list="${fail_list}${func} missing required validator: $v\n"
      elif [ "$v_line" -gt "$mutate_line" ]; then
        fail_list="${fail_list}${func} calls $v (line $v_line) AFTER _locked_mutate (line $mutate_line)\n"
      fi
    done
  done

  [ -z "$fail_list" ] || {
    printf 'Policy-validator ordering violations:\n%b' "$fail_list"
    fail "pre-lock policy-validator ordering violated"
  }
}

@test "static: every multi-line function in design-record.sh closes at column 0" {
  # Style guard: _extract_fn_body relies on `^}$` to find function ends.
  # An indented closing brace would cause the extractor to overshoot and
  # silently capture subsequent functions, making static tests vacuous.
  [ -f "$SCRIPTS_DIR/design-record.sh" ] || fail "design-record.sh does not exist"

  local script="$SCRIPTS_DIR/design-record.sh"

  # Top-level guard: no indented closing braces anywhere in the script.
  # Catches the LAST function (where the header-count check below can't
  # detect overshoot because there's no subsequent function header to find).
  ! grep -nE '^[[:space:]]+\}[[:space:]]*$' "$script" || \
    fail "indented closing brace found — column-0 convention violated"

  # Find all multi-line function declarations (exclude single-line `f() { ...; }`)
  local func_names
  func_names="$(grep -E '^[a-z_][a-z0-9_]*\(\)' "$script" \
    | grep -vE '\{.*\}' \
    | sed 's/().*//' || true)"
  [ -n "$func_names" ] || fail "no multi-line functions found"

  # For each multi-line function, _extract_fn_body must capture exactly one
  # function header.  If the closing brace is indented, the awk extractor
  # overshoots and the body contains a second `^funcname()` header line.
  local func fail_list=""
  for func in $func_names; do
    local body header_count
    body="$(_extract_fn_body "$func" "$script")"
    header_count="$(printf '%s\n' "$body" | grep -cE '^[a-z_][a-z0-9_]*\(\)' || true)"
    if [ "$header_count" -ne 1 ]; then
      fail_list="${fail_list}${func}: extracted body contains $header_count function headers (expected 1) — closing brace likely indented\n"
    fi
  done

  [ -z "$fail_list" ] || {
    printf 'Functions whose extraction overshoots:\n%b' "$fail_list"
    fail "column-0 brace convention violated — _extract_fn_body would overshoot"
  }
}


# =========================================================================
# Consumers ignore design state in artifact frontmatter
# =========================================================================

@test "consumers ignore design state in artifact frontmatter — record wins" {
  assert_script_exists
  seed_frontmatter_story "approved"
  seed_frontmatter_ux "approved"
  seed_minimal_record "draft" 1

  run "$SCRIPT" show
  [ "$status" -eq 0 ]
  [[ "$output" == *"draft"* ]] || fail "show reports something other than 'draft'"
  [[ "$output" != *"approved"* ]] || fail "show consults frontmatter 'approved' state"

  run "$SCRIPT" status
  [ "$status" -eq 0 ]
  [[ "$output" == *"draft"* ]] || fail "status reports something other than 'draft'"

  run "$SCRIPT" check-convergence
  [[ "$output" != *"approved"* ]] || fail "convergence consults frontmatter state"
}

@test "consumers ignore frontmatter: absent record blocks regardless of frontmatter" {
  assert_script_exists
  seed_frontmatter_story "approved"
  seed_frontmatter_ux "approved"
  [ ! -f "$RECORD" ] || rm -f "$RECORD"

  run "$SCRIPT" status
  [ "$status" -ne 0 ] || fail "absent record should block despite frontmatter approval"
  [[ "$output" == *"absent"* ]] || fail "should report absent, not read frontmatter"
}


# =========================================================================
# Not-applicable pass
# =========================================================================

@test "not-applicable pass: sets applicability and appends audit entry" {
  assert_script_exists
  seed_minimal_record "draft" 1

  run "$SCRIPT" not-applicable --actor "test-actor"
  [ "$status" -eq 0 ] || fail "not-applicable failed: $output"

  local applicability
  applicability="$(yq '.applicability' "$RECORD")"
  [ "$applicability" = "not-applicable" ] || fail "applicability not set to not-applicable"

  local last_event
  last_event="$(yq '.audit[-1].event' "$RECORD")"
  [ "$last_event" = "not-applicable-pass" ] || fail "expected not-applicable-pass audit entry"
}


# =========================================================================
# Corrupt record handling
# =========================================================================

@test "corrupt YAML rejected with diagnostic naming record path" {
  assert_script_exists
  mkdir -p "$STATE_DIR"
  printf 'this: is: not: valid: yaml: [unterminated' > "$RECORD"

  run "$SCRIPT" show
  [ "$status" -ne 0 ] || fail "corrupt YAML should be rejected"
  [[ "$output" == *"design-record"* ]] || fail "diagnostic should name the record"
}


# =========================================================================
# PROJECT_ROOT precedence
# =========================================================================

@test "PROJECT_ROOT precedence: CLAUDE_PROJECT_ROOT used when PROJECT_ROOT unset" {
  assert_script_exists

  local alt_root="$TEST_TMP/alt-root"
  mkdir -p "$alt_root/.gaia/state"
  seed_minimal_record "draft" 1
  cp "$RECORD" "$alt_root/.gaia/state/design-record.yaml"

  run env -u PROJECT_ROOT -u PROJECT_PATH \
    CLAUDE_PROJECT_ROOT="$alt_root" \
    "$SCRIPT" status
  [ "$status" -eq 0 ] || fail "should resolve via CLAUDE_PROJECT_ROOT"
  [[ "$output" == *"draft"* ]] || fail "should read the record from alt-root"
}


# =========================================================================
# (AC5) init refuses when a record already exists (review-rework item 1)
# =========================================================================

@test "(AC5) init refuses when a record already exists and leaves it byte-identical" {
  assert_script_exists

  # Create an initial record via the writer
  run "$SCRIPT" init \
    --reference "original-ref" \
    --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "first init failed: $output"

  # Build up state: transition + approval + override so the record is populated
  seed_roster_gaia
  run "$SCRIPT" transition --to "review" --actor "test-actor"
  [ "$status" -eq 0 ] || fail "transition failed: $output"
  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve failed: $output"
  run "$SCRIPT" add-override --actor "admin" --reason "unblocking" --entry-point "/test"
  [ "$status" -eq 0 ] || fail "add-override failed: $output"

  # Snapshot: sha256 + inode + mtime
  capture_record_state "$RECORD"

  # Second init must refuse
  run "$SCRIPT" init \
    --reference "new-ref" \
    --discovered-via "project-artifacts" \
    --actor "evil"
  [ "$status" -ne 0 ] || fail "second init should be refused but exited 0"

  # Record must be byte-identical
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"

  # Diagnostic must name the record path and tell the user to use mutation verbs
  [[ "$output" == *"$RECORD"* ]] || [[ "$output" == *"design-record"* ]] || \
    fail "diagnostic does not name the record path"
  [[ "$output" == *"transition"* ]] || [[ "$output" == *"mutation"* ]] || [[ "$output" == *"already exists"* ]] || \
    fail "diagnostic does not guide the user to use mutation verbs"
}


# =========================================================================
# (AC5) init refuses when record path is a symlink (review-rework item 2)
# =========================================================================

@test "(AC5) init refuses when record path is a symlink and target is untouched" {
  assert_script_exists
  mkdir -p "$STATE_DIR"

  # Plant a symlink at the record path pointing to a target file
  local target="$TEST_TMP/symlink-target.yaml"
  printf 'original-content: true\n' > "$target"
  local pre_target_sha
  pre_target_sha="$(_sha256_file "$target")"

  ln -sf "$target" "$RECORD"
  [ -L "$RECORD" ] || fail "symlink not created"

  run "$SCRIPT" init \
    --reference "sym-ref" \
    --discovered-via "project-artifacts"
  [ "$status" -ne 0 ] || fail "init should refuse when record path is a symlink"
  [[ "$output" == *"refusing to follow"* ]] || \
    fail "diagnostic does not contain the symlink-guard phrase 'refusing to follow'"
  [[ "$output" != *"already exists"* ]] || \
    fail "existing-record guard fired instead of the symlink guard"

  # Symlink target must be untouched
  local post_target_sha
  post_target_sha="$(_sha256_file "$target")"
  [ "$pre_target_sha" = "$post_target_sha" ] || \
    fail "symlink target was modified: $pre_target_sha -> $post_target_sha"
}


# =========================================================================
# (AC-EC3) field-level audit tampering detected by digest chain (review-rework item 3)
# =========================================================================

@test "(AC-EC3) field-level audit entry tampering detected by digest chain" {
  assert_script_exists
  seed_minimal_record "draft" 1

  # Build a 3-entry trail via legitimate transitions
  run "$SCRIPT" transition --to "review" --actor "actor-a"
  [ "$status" -eq 0 ] || fail "transition 1 failed: $output"
  run "$SCRIPT" transition --to "review" --actor "actor-b"
  [ "$status" -eq 0 ] || fail "transition 2 failed: $output"
  run "$SCRIPT" transition --to "review" --actor "actor-c"
  [ "$status" -eq 0 ] || fail "transition 3 failed: $output"

  # Baseline: integrity holds
  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "integrity check failed on legitimate record: $output"

  # Tamper: change a FIELD of audit[1] without touching the digest
  yq -i '.audit[1].actor = "TAMPERED"' "$RECORD"

  # verify-integrity must detect the tamper via the digest chain
  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "field-level tampering in audit[1].actor was not detected"
  [[ "$output" == *"digest"* ]] || [[ "$output" == *"integrity"* ]] || \
    fail "expected digest-chain diagnostic, got: $output"

  # Also: the NEXT mutation verb must refuse (the in-lock chain check)
  run "$SCRIPT" transition --to "stale" --actor "attacker"
  [ "$status" -ne 0 ] || fail "mutation verb should refuse on tampered record"
}


# =========================================================================
# (AC4) convergence gate rejects review->approved without convergence (review-rework item 4)
# =========================================================================

@test "(AC4) review->approved refused without convergence and record unchanged" {
  assert_script_exists
  seed_review_with_roster  # review state, roster with stakeholder-A and stakeholder-B

  # Do NOT approve any stakeholders — convergence is not satisfied
  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to "approved" --actor "test-actor"
  [ "$status" -ne 0 ] || fail "review->approved should be refused without convergence"

  # Record must be unchanged (no side effects from the failed transition)
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"

  # Diagnostic must mention convergence or missing stakeholders
  [[ "$output" == *"converge"* ]] || [[ "$output" == *"not-converged"* ]] || \
    [[ "$output" == *"blocked"* ]] || [[ "$output" == *"missing"* ]] || \
    fail "expected convergence-refusal diagnostic, got: $output"
}

@test "(AC4) review->approved refused with partial convergence" {
  assert_script_exists
  seed_review_with_roster

  # Approve only ONE of the two required stakeholders
  run "$SCRIPT" approve --stakeholder "stakeholder-A" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve A failed: $output"

  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to "approved" --actor "test-actor"
  [ "$status" -ne 0 ] || fail "review->approved should be refused with partial convergence"
  [[ "$output" == *"stakeholder-B"* ]] || [[ "$output" == *"not-converged"* ]] || \
    [[ "$output" == *"blocked"* ]] || [[ "$output" == *"missing"* ]] || \
    fail "diagnostic should identify the missing stakeholder"
}


# =========================================================================
# (AC4) illegal enum: distinct enum-validator diagnostic (review-rework item 5)
# =========================================================================

@test "(AC4) illegal enum values produce the enum-validator diagnostic distinct from transition" {
  assert_script_exists
  seed_minimal_record "draft" 1

  # Try an illegal enum value — should hit _assert_valid_state with "legal values:"
  run "$SCRIPT" transition --to "BOGUS"
  [ "$status" -ne 0 ] || fail "BOGUS should be rejected"
  [[ "$output" == *"legal values:"* ]] || \
    fail "expected enum-validator diagnostic 'legal values:', got: $output"

  # Now try a legal enum value on an illegal EDGE — should hit _assert_legal_transition
  # with "legal edges:" (NOT "legal values:")
  run "$SCRIPT" transition --to "approved"
  [ "$status" -ne 0 ] || fail "draft->approved should be rejected"
  [[ "$output" == *"legal edges:"* ]] || \
    fail "expected transition-validator diagnostic 'legal edges:', got: $output"
  # This diagnostic must NOT contain "legal values:" — it comes from a different guard
  [[ "$output" != *"legal values:"* ]] || \
    fail "illegal-transition diagnostic should not contain 'legal values:' — guards are indistinct"
}


# =========================================================================
# (AC3) concurrent test with generous lock timeout (review-rework item 6)
# =========================================================================


# =========================================================================
# (AC4) add-review --notes-ref field round-trip
# =========================================================================

@test "(AC4) add-review writes notes-ref field when provided" {
  assert_script_exists
  seed_review_with_roster

  run "$SCRIPT" add-review \
    --verdict "approved" \
    --reviewer "reviewer-A" \
    --kind "internal" \
    --notes-ref ".gaia/artifacts/review-notes.md"
  [ "$status" -eq 0 ] || fail "add-review with --notes-ref failed: $output"

  local stored_ref
  stored_ref="$(yq '.reviews[-1].notes_ref' "$RECORD")"
  [ "$stored_ref" = ".gaia/artifacts/review-notes.md" ] || \
    fail "notes_ref not stored: expected '.gaia/artifacts/review-notes.md', got '$stored_ref'"
}

@test "(AC4) add-review omits notes-ref when not provided" {
  assert_script_exists
  seed_review_with_roster

  # First verify that --notes-ref IS a recognized option (added by this story)
  local help_output
  help_output="$(grep -c 'notes.ref\|notes_ref' "$SCRIPT" 2>/dev/null || true)"
  [ "$help_output" -gt 0 ] || fail "design-record.sh does not recognize --notes-ref yet"

  run "$SCRIPT" add-review \
    --verdict "approved" \
    --reviewer "reviewer-A" \
    --kind "internal"
  [ "$status" -eq 0 ] || fail "add-review without --notes-ref failed: $output"

  local stored_ref
  stored_ref="$(yq '.reviews[-1].notes_ref' "$RECORD" 2>/dev/null)"
  # notes_ref should be absent (null) when not provided — backward compat
  [ "$stored_ref" = "null" ] || [ -z "$stored_ref" ] || \
    fail "notes_ref should be absent when not provided, got '$stored_ref'"
}

@test "(AC4) notes-ref round-trip with special characters" {
  assert_script_exists
  seed_review_with_roster

  # Payload containing quotes, $, backticks, newlines, and unicode
  local payload
  payload="$(printf 'path/with "quotes" and $dollar and \x60backtick\x60\nand newline and \xc3\xb1 and \xf0\x9f\x8e\xa8')"

  run "$SCRIPT" add-review \
    --verdict "approved" \
    --reviewer "reviewer-A" \
    --kind "internal" \
    --notes-ref "$payload"
  [ "$status" -eq 0 ] || fail "add-review with special-char notes-ref failed: $output"

  local stored_ref
  stored_ref="$(yq '.reviews[-1].notes_ref' "$RECORD")"
  [ "$stored_ref" = "$payload" ] || \
    fail "notes_ref not round-tripped: expected <<<$payload>>> got <<<$stored_ref>>>"
}


# =========================================================================
# (AC4) writer enum guards — verdict and kind validation
# =========================================================================

@test "(AC4) add-review refuses an unknown verdict and leaves the record byte-identical" {
  assert_script_exists
  seed_review_with_roster

  capture_record_state "$RECORD"

  run "$SCRIPT" add-review \
    --verdict "bogus" \
    --reviewer "tester" \
    --kind "internal"
  [ "$status" -ne 0 ] || fail "add-review should refuse unknown verdict 'bogus'"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
  assert_no_lock_or_tmp "$(dirname "$RECORD")" "$(basename "$RECORD")"
}

@test "(AC4) add-review refuses an unknown kind and leaves the record byte-identical" {
  assert_script_exists
  seed_review_with_roster

  capture_record_state "$RECORD"

  run "$SCRIPT" add-review \
    --verdict "approved" \
    --reviewer "tester" \
    --kind "fantasy"
  [ "$status" -ne 0 ] || fail "add-review should refuse unknown kind 'fantasy'"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
  assert_no_lock_or_tmp "$(dirname "$RECORD")" "$(basename "$RECORD")"
}

@test "(AC4) mutant: removing the enum guard admits a schema-invalid review" {
  # This test proves the enum guard (_assert_valid_verdict) is load-bearing.
  # It first asserts the function exists in the source, then neutralises it
  # in a copy and verifies that bogus verdicts slip through.
  assert_script_exists

  # Step 1: the _assert_valid_verdict function must exist — fail if absent
  grep -q '^_assert_valid_verdict()' "$SCRIPT" || \
    fail "_assert_valid_verdict function not found in design-record.sh — the enum guard has not been added yet"

  # Step 2: neutralise the function in a copy and prove bogus verdicts pass
  seed_review_with_roster
  local mutant_script="$TEST_TMP/design-record-mutant.sh"
  cp "$SCRIPT" "$mutant_script"
  # The copy needs the lib/ directory for acquire-lock.sh sourcing
  ln -sfn "$SCRIPTS_DIR/lib" "$TEST_TMP/lib"
  # Replace the function body with a no-op, preserving the function header
  # so _parse_opts and callers still resolve, but the guard does nothing.
  sed -i.bak '/^_assert_valid_verdict()/,/^}$/c\
_assert_valid_verdict() {\
  : # neutralised by mutant test\
}' "$mutant_script"
  chmod +x "$mutant_script"

  # The neutralised copy must still contain the function header
  grep -q '^_assert_valid_verdict()' "$mutant_script" || \
    fail "sed neutralisation failed — function header not found in mutant copy"

  run env PROJECT_ROOT="$TEST_TMP" "$mutant_script" add-review \
    --verdict "bogus" \
    --reviewer "tester" \
    --kind "internal"
  [ "$status" -eq 0 ] || \
    fail "mutant: neutralising _assert_valid_verdict should admit schema-invalid reviews, but exit=$status: $output"
}


# =========================================================================
# (AC4) schema conformance — escalated verdict
# =========================================================================

@test "(AC4) schema accepts escalated as a review verdict" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  # Create a fixture record with verdict: escalated
  local fixture="$TEST_TMP/escalated-fixture.yaml"
  cat > "$fixture" <<'FIXTURE'
schema_version: "1.0"
applicability: applicable
design_state: review
iteration: 1
project:
  reference: "test-ref"
  discovered_via: "created"
  questionnaire_record: "q.md"
reviews:
  - iteration: 1
    kind: stakeholder
    verdict: escalated
    actor: reviewer-A
    at: "2026-01-01T00:00:00Z"
approvals: []
overrides: []
audit: []
audit_head:
  count: 0
  last_digest: ""
FIXTURE

  # Convert to JSON for schema validation
  local json_fixture="$TEST_TMP/escalated-fixture.json"
  yq -o=json "$fixture" > "$json_fixture"

  # Validate via shared helper
  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$json_fixture"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot proceed"
  [ "$status" -eq 0 ] || fail "schema should accept verdict: escalated, but validation failed: $output"
}

# =========================================================================
# Symlink refusal on mutating verbs (shared mutate path)
# =========================================================================

@test "transition refuses a symlinked record and target stays byte-identical" {
  assert_script_exists
  seed_minimal_record "draft" 1

  # Move the real record aside and plant a symlink at RECORD_PATH
  local real_file="$TEST_TMP/real-record.yaml"
  mv "$RECORD" "$real_file"
  ln -s "$real_file" "$RECORD"
  [ -L "$RECORD" ] || fail "symlink not created"

  local pre_sha
  pre_sha="$(_sha256_file "$real_file")"

  run "$SCRIPT" transition --to review --actor test
  [ "$status" -ne 0 ] || fail "transition should refuse a symlinked record but exited 0"
  [[ "$output" == *"symlink"* ]] || fail "diagnostic should mention symlink"

  # Target must be untouched
  local post_sha
  post_sha="$(_sha256_file "$real_file")"
  [ "$pre_sha" = "$post_sha" ] || fail "symlink target was modified"
}

@test "add-review refuses a symlinked record and target stays byte-identical" {
  assert_script_exists
  seed_minimal_record "review" 1

  local real_file="$TEST_TMP/real-record.yaml"
  mv "$RECORD" "$real_file"
  ln -s "$real_file" "$RECORD"
  [ -L "$RECORD" ] || fail "symlink not created"

  local pre_sha
  pre_sha="$(_sha256_file "$real_file")"

  run "$SCRIPT" add-review --verdict approved --reviewer tester --kind internal
  [ "$status" -ne 0 ] || fail "add-review should refuse a symlinked record but exited 0"
  [[ "$output" == *"symlink"* ]] || fail "diagnostic should mention symlink"

  local post_sha
  post_sha="$(_sha256_file "$real_file")"
  [ "$pre_sha" = "$post_sha" ] || fail "symlink target was modified"
}

@test "mutant: removing the mutate-path symlink check lets transition proceed" {
  assert_script_exists
  seed_review_with_roster

  # Move the real record aside and plant a symlink
  local real_file="$TEST_TMP/real-record-mutant.yaml"
  mv "$RECORD" "$real_file"
  ln -s "$real_file" "$RECORD"

  # Create a mutant copy with the _preflight_mutate symlink guard replaced
  # by a no-op function that only calls _preflight_read (the original body
  # before the hardening added the -L check).
  local mutant_script="$TEST_TMP/design-record-mutant-sym.sh"
  cp "$SCRIPT" "$mutant_script"
  ln -sfn "$SCRIPTS_DIR/lib" "$TEST_TMP/lib"

  # Replace _preflight_mutate() body: strip the entire function and replace
  # with one that just calls _preflight_read (no symlink check)
  awk '
    /^_preflight_mutate\(\)/ {
      print "_preflight_mutate() {"
      print "  _preflight_read"
      print "}"
      # Skip until the closing brace of the original function
      while ((getline line) > 0) {
        if (line ~ /^\}$/) break
      }
      next
    }
    { print }
  ' "$mutant_script" > "$mutant_script.tmp"
  mv "$mutant_script.tmp" "$mutant_script"
  chmod +x "$mutant_script"

  run env PROJECT_ROOT="$TEST_TMP" "$mutant_script" transition --to review --actor test
  [ "$status" -eq 0 ] || \
    fail "mutant: removing the symlink check should let transition proceed, but exit=$status: $output"
}

@test "(AC4) schema rejects an unknown review verdict" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  # Pre-check: the schema must include escalated as a valid verdict
  # (this story adds it).  If it's missing, the test is premature.
  grep -q '"escalated"' "$SCHEMA" || \
    fail "schema does not include 'escalated' as a valid verdict — schema update not applied yet"

  # Create a fixture record with verdict: bogus
  local fixture="$TEST_TMP/bogus-fixture.yaml"
  cat > "$fixture" <<'FIXTURE'
schema_version: "1.0"
applicability: applicable
design_state: review
iteration: 1
project:
  reference: "test-ref"
  discovered_via: "created"
  questionnaire_record: "q.md"
reviews:
  - iteration: 1
    kind: stakeholder
    verdict: bogus
    actor: reviewer-A
    at: "2026-01-01T00:00:00Z"
approvals: []
overrides: []
audit: []
audit_head:
  count: 0
  last_digest: ""
FIXTURE

  local json_fixture="$TEST_TMP/bogus-fixture.json"
  yq -o=json "$fixture" > "$json_fixture"

  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$json_fixture"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot proceed"
  [ "$status" -ne 0 ] || fail "schema should reject verdict: bogus, but validation passed"
}

# =========================================================================
# Stale-to-review iteration bump (AC8)
# =========================================================================

@test "(AC8) stale-to-review bumps iteration and invalidates pre-stale approvals" {
  assert_script_exists

  seed_roster_gaia
  # Init and drive to approved at iteration 1
  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-A --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-B --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to approved --actor ci
  [ "$status" -eq 0 ]

  # Transition to stale
  run "$SCRIPT" transition --to stale --actor ci
  [ "$status" -eq 0 ]

  # Transition stale -> review: should bump iteration to 2
  run "$SCRIPT" transition --to review --actor ci --force-iteration "design was updated for convergence test"
  [ "$status" -eq 0 ]

  local iter
  iter="$(yq '.iteration' "$RECORD")"
  [ "$iter" -eq 2 ] || fail "iteration should be 2 after stale-to-review but is $iter"

  # Check-convergence should report not-converged
  run "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || [[ "$output" == *"not-converged"* ]] \
    || fail "should report not-converged after iteration bump"

  # Transition to approved should fail (no fresh approval at iter 2)
  run "$SCRIPT" transition --to approved --actor ci
  [ "$status" -ne 0 ] || fail "transition to approved should fail without fresh approvals"

  # Approve at iteration 2 and transition
  run "$SCRIPT" approve --stakeholder stakeholder-A --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-B --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to approved --actor ci
  [ "$status" -eq 0 ]

  iter="$(yq '.iteration' "$RECORD")"
  [ "$iter" -eq 2 ] || fail "iteration should still be 2 after approval but is $iter"
}

# =========================================================================
# Schema conformance for audit integration fields
# =========================================================================

@test "schema conformance: audit entry with integration_state and integration_source" {
  assert_script_exists
  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"

  # Init a record and transition to stale with integration options
  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state available --integration-source attested
  [ "$status" -eq 0 ] || fail "transition with integration options should succeed but got: $output"

  # Validate against schema
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot proceed"
  [ "$status" -eq 0 ] || fail "schema validation failed after transition with integration fields: $output"

  # Assert the audit entry has the fields
  local audit_int_state audit_int_source
  audit_int_state="$(yq '.audit[-1].integration_state' "$RECORD")"
  audit_int_source="$(yq '.audit[-1].integration_source' "$RECORD")"
  [ "$audit_int_state" = "available" ] || fail "audit integration_state should be available but is $audit_int_state"
  [ "$audit_int_source" = "attested" ] || fail "audit integration_source should be attested but is $audit_int_source"
}

# =========================================================================
# Writer option validation (both-or-neither, stale-only, enum)
# =========================================================================

@test "transition --integration-state without --integration-source is refused with both-required diagnostic" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to stale --actor ci --integration-state available
  [ "$status" -ne 0 ] || fail "should refuse --integration-state without --integration-source"

  # The diagnostic must name both options (not just "unknown option")
  [[ "$output" == *"integration-source"* ]] \
    || fail "diagnostic should name the missing --integration-source option but got: $output"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "transition --integration-source without --integration-state is refused with both-required diagnostic" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to stale --actor ci --integration-source probed
  [ "$status" -ne 0 ] || fail "should refuse --integration-source without --integration-state"

  # The diagnostic must name both options (not just "unknown option")
  [[ "$output" == *"integration-state"* ]] \
    || fail "diagnostic should name the missing --integration-state option but got: $output"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "transition --integration-state with invalid enum is refused with enum diagnostic" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state garbage --integration-source attested
  [ "$status" -ne 0 ] || fail "should refuse invalid --integration-state enum"

  # Must mention the invalid value (not just "unknown option")
  [[ "$output" == *"garbage"* ]] \
    || fail "diagnostic should name the invalid value 'garbage' but got: $output"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "transition --integration-source with invalid enum is refused with enum diagnostic" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state available --integration-source fabricated
  [ "$status" -ne 0 ] || fail "should refuse invalid --integration-source enum"

  # Must mention the invalid value (not just "unknown option")
  [[ "$output" == *"fabricated"* ]] \
    || fail "diagnostic should name the invalid value 'fabricated' but got: $output"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "transition --integration-state on non-stale transition is refused with stale-only diagnostic" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]

  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to review --actor ci \
    --integration-state available --integration-source attested
  [ "$status" -ne 0 ] || fail "should refuse integration options on draft-to-review"

  # Must mention stale (not just "unknown option")
  [[ "$output" == *"stale"* ]] || [[ "$output" == *"--to stale"* ]] \
    || fail "diagnostic should mention stale-only restriction but got: $output"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "transition --integration-state available --integration-source attested on stale succeeds" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state available --integration-source attested
  [ "$status" -eq 0 ] || fail "valid integration options on stale should succeed: $output"
}

# =========================================================================
# Mutant 6: stale-to-review without iteration bump
# =========================================================================

@test "(AC7) mutant: stale-to-review without iteration bump" {
  assert_script_exists

  seed_roster_gaia
  # Drive to approved at iteration 1
  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-A --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-B --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to approved --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to stale --actor ci
  [ "$status" -eq 0 ]

  # Original: stale -> review should bump iteration
  run "$SCRIPT" transition --to review --actor ci --force-iteration "design was updated for mutant test"
  [ "$status" -eq 0 ]
  local orig_iter
  orig_iter="$(yq '.iteration' "$RECORD")"
  [ "$orig_iter" -eq 2 ] || fail "original should bump iteration to 2 but got $orig_iter"

  # Reset for mutant
  rm -f "$RECORD"
  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-A --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" approve --stakeholder stakeholder-B --recorded-by ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to approved --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to stale --actor ci
  [ "$status" -eq 0 ]

  # Patch: remove stale from the iteration-bump condition so only
  # review-to-review bumps (the stale-to-review edge no longer bumps)
  local mutant_script="$TEST_TMP/design-record-mutant.sh"
  cp "$SCRIPT" "$mutant_script"
  ln -sfn "$SCRIPTS_DIR/lib" "$TEST_TMP/lib"
  sed 's/\[ "$current_state" = "review" \] || \[ "$current_state" = "stale" \]/[ "$current_state" = "review" ]/' \
    "$mutant_script" > "$TEST_TMP/mutant-patched.sh"
  mv "$TEST_TMP/mutant-patched.sh" "$mutant_script"
  chmod +x "$mutant_script"
  if cmp -s "$SCRIPT" "$mutant_script"; then fail "patch did not apply"; fi

  run env PROJECT_ROOT="$TEST_TMP" "$mutant_script" transition --to review --actor ci --force-iteration "design was updated for mutant test"
  [ "$status" -eq 0 ]

  local mutant_iter
  mutant_iter="$(yq '.iteration' "$RECORD")"
  [ "$mutant_iter" -eq 1 ] || fail "mutant should keep iteration at 1 but got $mutant_iter"
}



# =========================================================================
# Bash 3.2 portability — empty-array expansion under set -u
# =========================================================================

@test "static: no bare empty-array expansion in design-record.sh or design-stale-transition.sh" {
  # Under bash 3.2 with set -u, "${arr[@]}" on an empty array is an
  # unbound-variable error. The safe form is ${arr[@]+"${arr[@]}"} or
  # branching into separate calls. Grep for the bare pattern and reject it.
  local violations=""
  local f
  for f in "$SCRIPTS_DIR/design-record.sh" "$SCRIPTS_DIR/design-stale-transition.sh"; do
    [ -f "$f" ] || continue
    # Match "${name[@]}" but NOT ${name[@]+"${name[@]}"}
    # The grep finds lines with "${...[@]}" and filters out the safe +"-guarded form
    local bare
    bare="$(grep -nE '"\$\{[a-z_]+\[@\]\}"' "$f" | grep -vE '\[@\]\+' || true)"
    if [ -n "$bare" ]; then
      violations="${violations}${f}:\n${bare}\n"
    fi
  done
  [ -z "$violations" ] || {
    printf 'Bare empty-array expansion (breaks bash 3.2 under set -u):\n%b\n' "$violations"
    fail "use branching or the \${arr[@]+...} form instead"
  }
}

@test "runtime: transition --to review under /bin/bash produces the correct state" {
  assert_script_exists

  # Run init then transition --to review under /bin/bash explicitly
  # (catches the bash 3.2 empty-array regression on macOS;
  # meaningful on Linux CI too as it proves the code path)
  /bin/bash "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  /bin/bash "$SCRIPT" transition --to review --actor ci

  local state iter audit_count
  state="$(yq '.design_state' "$RECORD")"
  iter="$(yq '.iteration' "$RECORD")"
  audit_count="$(yq '.audit | length' "$RECORD")"

  [ "$state" = "review" ] || fail "design_state should be review but is $state"
  [ "$iter" -eq 1 ] || fail "iteration should be 1 but is $iter"
  [ "$audit_count" -ge 2 ] || fail "audit should have at least 2 entries (init + transition) but has $audit_count"
}

# =========================================================================
# (AC2) add-override with sprint-id records sprint_id in override entry and audit
# =========================================================================

@test "(AC2) add-override with sprint-id records sprint_id in override entry and audit" {
  assert_script_exists
  "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  "$SCRIPT" transition --to review --actor ci

  run "$SCRIPT" add-override \
    --actor "test-actor" \
    --reason "overriding for deployment" \
    --entry-point "gaia-dev-story" \
    --sprint-id sprint-82
  [ "$status" -eq 0 ] || fail "add-override with --sprint-id failed: $output"

  local ov_sprint
  ov_sprint="$(yq -r '.overrides[-1].sprint_id' "$RECORD")"
  [ "$ov_sprint" = "sprint-82" ] || fail "override entry sprint_id should be sprint-82 but is $ov_sprint"

  local audit_sprint
  audit_sprint="$(yq -r '[.audit[] | select(.event == "override")][-1].sprint_id' "$RECORD")"
  [ "$audit_sprint" = "sprint-82" ] || fail "audit override entry sprint_id should be sprint-82 but is $audit_sprint"
}

# =========================================================================
# (AC2) add-override rejects malformed sprint-id before lock
# =========================================================================

@test "(AC2) add-override rejects malformed sprint-id before lock" {
  assert_script_exists
  "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  "$SCRIPT" transition --to review --actor ci

  local pre_hash
  pre_hash="$(shasum -a 256 "$RECORD" | awk '{print $1}')"

  run "$SCRIPT" add-override \
    --actor "test-actor" \
    --reason "overriding for deployment" \
    --entry-point "gaia-dev-story" \
    --sprint-id "bad-value"
  [ "$status" -ne 0 ] || fail "add-override should reject malformed sprint-id"

  # Must be a specific format-rejection diagnostic, not "unknown option"
  [[ "$output" != *"unknown option"* ]] \
    || fail "rejection should be a format diagnostic, not 'unknown option'; got: $output"
  [[ "$output" == *"bad-value"* ]] \
    || fail "rejection should name the bad value; got: $output"
  [[ "$output" == *"sprint-"* ]] \
    || fail "rejection should name the expected sprint-N pattern; got: $output"

  local post_hash
  post_hash="$(shasum -a 256 "$RECORD" | awk '{print $1}')"
  [ "$pre_hash" = "$post_hash" ] || fail "record should be unchanged after malformed sprint-id rejection"
}

# =========================================================================
# (AC-EC6) add-override without sprint-id succeeds and schema accepts (regression guard)
# =========================================================================

@test "(AC-EC6) add-override without sprint-id succeeds and schema accepts" {
  assert_script_exists
  "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  "$SCRIPT" transition --to review --actor ci

  run "$SCRIPT" add-override \
    --actor "test-actor" \
    --reason "overriding for deployment" \
    --entry-point "gaia-dev-story"
  [ "$status" -eq 0 ] || fail "add-override without --sprint-id should succeed: $output"

  # Key must be absent, not null
  local has_key
  has_key="$(yq -o=json '.overrides[-1] | has("sprint_id")' "$RECORD")"
  [ "$has_key" = "false" ] || fail "override entry should not have sprint_id key but has it"

  # Schema validation
  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "no JSON-schema validator available — cannot validate"
  [ "$status" -eq 0 ] || fail "schema validation failed on record without sprint_id: $output"
}

# =========================================================================
# (AC2) schema accepts override with sprint_id
# =========================================================================

@test "(AC2) schema accepts override with sprint_id" {
  assert_script_exists
  "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  "$SCRIPT" transition --to review --actor ci

  run "$SCRIPT" add-override \
    --actor "test-actor" \
    --reason "overriding for deployment" \
    --entry-point "gaia-dev-story" \
    --sprint-id sprint-42
  [ "$status" -eq 0 ] || fail "add-override with --sprint-id failed: $output"

  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "no JSON-schema validator available — cannot validate"
  [ "$status" -eq 0 ] || fail "schema validation failed on record with sprint_id: $output"
}

# =========================================================================
# (AC2) mutant: schema rejects sprint_id when property removed
# =========================================================================

@test "(AC2) mutant: schema rejects sprint_id when property removed" {
  assert_script_exists
  "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  "$SCRIPT" transition --to review --actor ci

  run "$SCRIPT" add-override \
    --actor "test-actor" \
    --reason "overriding for deployment" \
    --entry-point "gaia-dev-story" \
    --sprint-id sprint-42
  [ "$status" -eq 0 ] || fail "add-override with --sprint-id failed: $output"

  # Create a mutant schema without the sprint_id property in overrides
  local mutant_schema="$TEST_TMP/mutant-schema.json"
  jq 'del(.properties.overrides.items.properties.sprint_id)' "$SCHEMA" > "$mutant_schema"

  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$mutant_schema" "$RECORD"
  [ "$status" -ne 3 ] || fail "no JSON-schema validator available — cannot validate"
  [ "$status" -eq 1 ] || fail "mutant schema should reject record with sprint_id (status=$status): $output"
}


# =========================================================================
# Fail-closed approval gate — vacuous convergence and merged roster
# =========================================================================

# --- Stakeholder fixture helper: seeds a file shaped like /gaia-create-stakeholder output ---
_seed_stakeholder() {
  local dir="$1" slug="$2" name="$3"
  shift 3
  local tags_yaml="["
  local first=1
  for t in "$@"; do
    if [ "$first" -eq 1 ]; then first=0; else tags_yaml="${tags_yaml}, "; fi
    tags_yaml="${tags_yaml}${t}"
  done
  tags_yaml="${tags_yaml}]"
  mkdir -p "$dir"
  cat > "$dir/${slug}.md" <<EOF
---
name: ${name}
tags: ${tags_yaml}
---
EOF
}

# _seed_stakeholder_with_slug DIR SLUG NAME SLUG_FIELD TAG...
_seed_stakeholder_with_slug() {
  local dir="$1" slug="$2" name="$3" slug_field="$4"
  shift 4
  local tags_yaml="["
  local first=1
  for t in "$@"; do
    if [ "$first" -eq 1 ]; then first=0; else tags_yaml="${tags_yaml}, "; fi
    tags_yaml="${tags_yaml}${t}"
  done
  tags_yaml="${tags_yaml}]"
  mkdir -p "$dir"
  cat > "$dir/${slug}.md" <<EOF
---
name: ${name}
slug: ${slug_field}
tags: ${tags_yaml}
---
EOF
}

# _seed_malformed_stakeholder DIR SLUG — frontmatter with no closing ---
_seed_malformed_stakeholder() {
  local dir="$1" slug="$2"
  mkdir -p "$dir"
  cat > "$dir/${slug}.md" <<EOF
---
name: Malformed
tags: [design]
EOF
}

@test "(AC1) vacuous roster fails closed on convergence and transition --to approved" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Sub-scenario 1: no roster directory
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should fail (rc!=0) with no roster dir, got rc=0"
  [[ "$output" == *"vacuous-convergence"* ]] || \
    fail "expected vacuous-convergence in stdout, got: $output"

  # Sub-scenario 2: transition --to approved must be refused
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" transition --to approved --actor "test"
  [ "$status" -ne 0 ] || fail "transition --to approved should be refused with vacuous roster"

  # design_state must remain review
  local state
  state="$(yq '.design_state' "$RECORD")"
  [ "$state" = "review" ] || fail "design_state should remain review, got: $state"

  # Sub-scenario 3: roster exists but no design/ux-tagged stakeholder
  seed_minimal_record "review" 1
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "pm" "Product Manager" "product"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should fail with no design/ux-tagged stakeholder"
  [[ "$output" == *"vacuous-convergence"* ]] || \
    fail "expected vacuous-convergence with untagged roster, got: $output"
}

@test "(AC6) merged roster with filename-as-slug and case-insensitive tag recognises stakeholder" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Seed a stakeholder shaped like /gaia-create-stakeholder output:
  # kebab-case filename, design tag, NO slug: field
  _seed_stakeholder "$TEST_TMP/custom/stakeholders" "alice" "Alice" "design"

  # check-convergence should report alice as a required stakeholder
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged (alice has not approved)"
  [[ "$output" == *"alice"* ]] || \
    fail "expected alice in missing stakeholders, got: $output"
  [[ "$output" == *"not-converged"* ]] || \
    fail "expected not-converged in output, got: $output"

  # Approve alice and check convergence again
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder "alice" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve should accept alice from merged roster: $output"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -eq 0 ] || fail "convergence should hold after alice approved: $output"
  [[ "$output" == *"converged"* ]] || \
    fail "expected converged in output, got: $output"

  # Both locations: .gaia/ + root
  seed_minimal_record "review" 1
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "alice" "Alice" "design"
  _seed_stakeholder "$TEST_TMP/custom/stakeholders" "bob" "Bob" "ux"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged with unapproved stakeholders"
  [[ "$output" == *"alice"* ]] || fail "expected alice in missing list: $output"
  [[ "$output" == *"bob"* ]] || fail "expected bob in missing list: $output"
}

@test "(AC-EC1) empty roster directory returns non-zero with no-tagged-stakeholders diagnostic" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Create empty roster directory (no .md files)
  mkdir -p "$TEST_TMP/.gaia/custom/stakeholders"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should fail on empty roster directory"
  [[ "$output" == *"vacuous-convergence"* ]] || \
    fail "expected vacuous-convergence output, got: $output"
  # Must say "no design/ux-tagged stakeholders", not "no stakeholder directory"
  [[ "$output" == *"no design/ux-tagged stakeholders"* ]] || \
    fail "expected 'no design/ux-tagged stakeholders' diagnostic for empty dir, got: $output"
}

@test "(AC-EC2) mixed-case Design and UX tags recognised via case-insensitive match" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Seed with mixed-case tags
  local roster_dir="$TEST_TMP/.gaia/custom/stakeholders"
  mkdir -p "$roster_dir"
  cat > "$roster_dir/alice.md" <<'STAKE'
---
name: Alice
tags: ["Design", "UX"]
---
STAKE

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged (alice not approved)"
  [[ "$output" == *"alice"* ]] || \
    fail "expected alice recognised via case-insensitive match, got: $output"
  [[ "$output" == *"not-converged"* ]] || \
    fail "expected not-converged in output, got: $output"
}

@test "(AC-EC3) slug/filename disagreement warns and skips the stakeholder file" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Seed alice.md with slug: bob — disagreement
  _seed_stakeholder_with_slug "$TEST_TMP/.gaia/custom/stakeholders" "alice" "Alice" "bob" "design"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should fail when only file has slug disagreement"
  # The file should be skipped; with no other stakeholders, result is vacuous
  [[ "$output" == *"vacuous-convergence"* ]] || \
    fail "expected vacuous-convergence after skipping disagreeing file, got: $output"
  # Stderr must carry the specific disagreement warning naming both slugs
  [[ "$output" == *"slug"*"bob"*"disagrees"*"alice"* ]] || \
    fail "expected disagreement warning: slug 'bob' disagrees with filename 'alice', got: $output"

  # Sub-scenario 2: add a valid carol.md — should be the only required stakeholder
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "carol" "Carol" "design"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged (carol not approved)"
  [[ "$output" == *"carol"* ]] || \
    fail "expected carol in missing list, got: $output"
  [[ "$output" == *"slug"*"bob"*"disagrees"*"alice"* ]] || \
    fail "expected disagreement warning for skipped alice.md, got: $output"
}

@test "(AC-EC4) filename stem used as canonical slug when slug field is absent" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Seed product-owner.md with no slug: field (default /gaia-create-stakeholder output)
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "product-owner" "Product Owner" "design"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged"
  [[ "$output" == *"product-owner"* ]] || \
    fail "expected product-owner (filename stem) in missing list, got: $output"
}

@test "(AC-EC5) .gaia/ roster location takes precedence over root with no double-counting" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Same slug at both locations
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "pm" "PM (gaia)" "design"
  _seed_stakeholder "$TEST_TMP/custom/stakeholders" "pm" "PM (root)" "ux"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged"
  # Extract the missing: line and assert pm appears exactly once as a whole word
  local missing_line
  missing_line="$(printf '%s\n' "$output" | grep 'missing:' || true)"
  [ -n "$missing_line" ] || fail "expected a 'missing:' line in output, got: $output"
  local pm_count
  pm_count="$(printf '%s\n' "$missing_line" | grep -o -w 'pm' | wc -l | tr -d ' ')"
  [ "$pm_count" -eq 1 ] || fail "pm should appear exactly once in missing list (got $pm_count): $missing_line"
}

@test "(AC-EC6) approve records non-design-tagged stakeholder but convergence excludes it" {
  assert_script_exists
  seed_minimal_record "review" 1

  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "pm" "PM" "product"
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "alice" "Alice" "design"

  # Approve pm — should succeed (pm is on the roster even if not design-tagged)
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder "pm" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve should accept pm (known stakeholder): $output"

  # Convergence should still require alice, not pm
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged (alice not approved)"
  [[ "$output" == *"alice"* ]] || \
    fail "expected alice in missing list (pm has no design tag), got: $output"
}

@test "(AC-EC8) malformed frontmatter skipped with diagnostic before yq parsing" {
  assert_script_exists
  seed_minimal_record "review" 1

  _seed_malformed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "malformed"
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "valid" "Valid" "design"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged"
  # Stderr should name the malformed file
  [[ "$output" == *"malformed"* ]] || \
    fail "expected diagnostic naming malformed.md, got: $output"
  # valid should be the only required stakeholder — assert as whole word on missing: line
  local missing_line
  missing_line="$(printf '%s\n' "$output" | grep 'missing:' || true)"
  [ -n "$missing_line" ] || fail "expected a 'missing:' line in output, got: $output"
  grep -qw 'valid' <<<"$missing_line" || \
    fail "expected 'valid' as whole word in missing list, got: $missing_line"
  [[ "$output" == *"not-converged"* ]] || \
    fail "expected not-converged output, got: $output"
}

@test "(AC-EC9) merged roster includes root-level design-tagged stakeholder and approve accepts them" {
  assert_script_exists
  seed_minimal_record "review" 1

  # .gaia/ has only a non-design stakeholder
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "pm" "PM" "product"
  # Root has the design-tagged stakeholder
  _seed_stakeholder "$TEST_TMP/custom/stakeholders" "alice" "Alice" "design"

  # Convergence should find alice via the merged roster
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "convergence should be not-converged (alice not approved)"
  [[ "$output" == *"alice"* ]] || \
    fail "expected alice from root roster in missing list, got: $output"

  # Approve alice — the approve verb must find her via the merged roster
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder "alice" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "approve should accept alice from root roster: $output"

  # After approval, convergence should hold
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -eq 0 ] || fail "convergence should hold after alice approved: $output"
  [[ "$output" == *"converged"* ]] || \
    fail "expected converged after alice approved, got: $output"
}


# =========================================================================
# Mutant tests — automated verification that fail-closed fixes are guarded
# =========================================================================

@test "(AC5) mutant restoring a passing vacuous convergence is caught" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Copy the production script to a temp location
  local mutant_script="$TEST_TMP/design-record-mutant.sh"
  cp "$SCRIPT" "$mutant_script"
  ln -sfn "$SCRIPTS_DIR/lib" "$TEST_TMP/lib"

  # Apply mutation: change "return 1" after vacuous-convergence to "return 0"
  # in _check_convergence_at. The two vacuous paths both have return 1 after
  # printf 'vacuous-convergence'. Revert them to return 0.
  sed 's/printf '\''vacuous-convergence\\n'\''/printf '\''vacuous-convergence\\n'\''\n    return 0\n    # MUTANT-PATCHED/' \
    "$SCRIPT" > /dev/null 2>&1 || true  # dry run to check sed syntax

  # Simpler approach: directly replace "return 1" that follows the vacuous printf
  awk '
    /printf.*vacuous-convergence/ { saw_vacuous=1 }
    saw_vacuous && /return 1/ { sub(/return 1/, "return 0"); saw_vacuous=0 }
    { print }
  ' "$SCRIPT" > "$mutant_script"
  chmod +x "$mutant_script"

  # Assert the patch actually applied
  grep -q 'vacuous-convergence' "$mutant_script" || fail "mutant script missing vacuous-convergence"
  if cmp -s "$SCRIPT" "$mutant_script"; then fail "mutant patch did not apply — files identical"; fi
  # The patched file should have return 0 after vacuous, not return 1
  local patched_returns
  patched_returns="$(awk '/printf.*vacuous-convergence/{getline; print}' "$mutant_script" | head -2)"
  [[ "$patched_returns" == *"return 0"* ]] || fail "mutant should have 'return 0' after vacuous, got: $patched_returns"

  # Run convergence against the mutant: it should succeed (rc=0) — the bug
  run env PROJECT_ROOT="$TEST_TMP" "$mutant_script" check-convergence
  [ "$status" -eq 0 ] || fail "mutant should pass convergence (rc=0) but got rc=$status"

  # Run against the REAL script: it should fail (rc=1) — the fix
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" check-convergence
  [ "$status" -ne 0 ] || fail "real script should fail convergence (rc!=0) on vacuous roster"
}

@test "(AC-EC7) mutant restoring approve on an empty roster is caught" {
  assert_script_exists
  seed_minimal_record "review" 1

  local mutant_script="$TEST_TMP/design-record-mutant.sh"
  cp "$SCRIPT" "$mutant_script"
  ln -sfn "$SCRIPTS_DIR/lib" "$TEST_TMP/lib"

  # Apply mutation: in _assert_known_stakeholder, change "return 1" after
  # the "vacuous roster" warning to "return 0"
  awk '
    /^_assert_known_stakeholder/ { in_fn=1 }
    in_fn && /vacuous roster/ { saw_vacuous=1 }
    in_fn && saw_vacuous && /return 1/ { sub(/return 1/, "return 0"); saw_vacuous=0; in_fn=0 }
    { print }
  ' "$SCRIPT" > "$mutant_script"
  chmod +x "$mutant_script"

  # Assert the patch applied
  if cmp -s "$SCRIPT" "$mutant_script"; then fail "mutant patch did not apply — files identical"; fi

  # Run approve against the mutant: it should accept anyone (the bug)
  run env PROJECT_ROOT="$TEST_TMP" "$mutant_script" approve --stakeholder "anyone" --recorded-by "test"
  [ "$status" -eq 0 ] || fail "mutant should accept approve on empty roster but got rc=$status: $output"

  # Run against the REAL script: it should refuse (the fix)
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder "anyone" --recorded-by "test"
  [ "$status" -ne 0 ] || fail "real script should refuse approve on empty roster"
}


# =========================================================================
# Regex slug injection — approve must use literal matching
# =========================================================================

@test "(AC1) approve rejects regex-special slugs that would match as patterns" {
  assert_script_exists
  seed_minimal_record "review" 1

  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "alice" "Alice" "design"

  # '.*' as a slug must NOT match alice (or anything) — it is not on the roster
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder '.*' --recorded-by "test"
  [ "$status" -ne 0 ] || fail "approve should reject regex wildcard slug '.*'"

  # 'a.b' must NOT match 'aXb' — dot must be literal
  _seed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "aXb" "AXB" "design"
  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder 'a.b' --recorded-by "test"
  [ "$status" -ne 0 ] || fail "approve should reject regex dot slug 'a.b' (no file a.b.md exists)"
}


# =========================================================================
# Diagnostic accuracy — _assert_known_stakeholder on empty-but-existing roster
# =========================================================================

@test "(AC1) approve on existing roster with all files invalid gives accurate diagnostic" {
  assert_script_exists
  seed_minimal_record "review" 1

  # Roster directory exists, but the only file has malformed frontmatter
  _seed_malformed_stakeholder "$TEST_TMP/.gaia/custom/stakeholders" "malformed"

  run env PROJECT_ROOT="$TEST_TMP" "$SCRIPT" approve --stakeholder "anyone" --recorded-by "test"
  [ "$status" -ne 0 ] || fail "approve should reject on empty effective roster"
  # The diagnostic must NOT say "no stakeholder directory found" — the directory exists
  [[ "$output" != *"no stakeholder directory found"* ]] || \
    fail "diagnostic says 'no stakeholder directory found' but the directory exists, got: $output"
}

# =========================================================================
# Hash-chain single-pass verification — setup_file and new tests
# =========================================================================

# _gen_fixture N OUT TEMPLATE — generate a valid N-entry fixture with chained
# digests using constant process count (no per-entry loop).
_gen_fixture() {
  local n="$1" out="$2" tpl="$3"
  local gd
  gd="$(mktemp -d "$BATS_FILE_TMPDIR/gen.XXXXXX")"

  # One perl process generates raw JSON audit entries
  perl -e '
    my $n = shift;
    print "{\"audit\":[";
    for my $i (0 .. $n - 1) {
      print "," if $i;
      printf "{\"at\":\"2026-01-01T00:00:%02dZ\",\"actor\":\"actor-%d\",\"event\":\"state-transition\",\"design_state\":\"review\",\"iteration\":%d,\"from\":\"draft\",\"to\":\"review\"}", $i % 60, $i, $i + 1;
    }
    print "]}\n";
  ' "$n" > "$gd/raw.json"

  # One yq canonical pass
  "$REAL_YQ" -p=json -o=json -I=0 \
    '.audit[] | sort_keys(..) | del(._digest)' "$gd/raw.json" > "$gd/canon.txt"

  # One perl chain pass — appends _digest to each entry, prints last digest to stderr
  perl -MDigest::SHA=sha256_hex -ne '
    chomp;
    my $dg = sha256_hex($_ . "\n" . $p);
    $p = $dg;
    s/\}$/,"_digest":"$dg"}/;
    push @e, $_;
    END {
      print "[" . join(",", @e) . "]\n";
      print STDERR "$p\n";
    }
  ' "$gd/canon.txt" > "$gd/entries.json" 2> "$gd/last.txt"

  # One yq splice into the template
  E="$gd/entries.json" L="$(cat "$gd/last.txt")" N="$n" \
    "$REAL_YQ" \
      '.design_state="review"
       | .iteration=(strenv(N) | tonumber)
       | .audit=load(strenv(E))
       | .audit_head.count=(strenv(N) | tonumber)
       | .audit_head.last_digest=strenv(L)' \
      "$tpl" > "$out"
}

# _ms — milliseconds since epoch via perl Time::HiRes
_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time()*1000'; }

_chain_setup_generate() {
  local SCRIPTS
  SCRIPTS="$(cd "$BATS_TEST_DIRNAME/../scripts" && pwd)" || return 1

  # Generate a template from init (produces a valid v2 record with all required fields)
  local tp="$BATS_FILE_TMPDIR/tplproj"
  mkdir -p "$tp" || return 1
  PROJECT_ROOT="$tp" "$SCRIPTS/design-record.sh" init \
    --reference "test-ref" --discovered-via "project-artifacts" >/dev/null || return 1
  cp "$tp/.gaia/state/design-record.yaml" "$BATS_FILE_TMPDIR/template.yaml" || return 1

  # Generate fixtures: 3-entry, 10-entry, 200-entry
  _gen_fixture 3   "$BATS_FILE_TMPDIR/f3.yaml"   "$BATS_FILE_TMPDIR/template.yaml" || return 1
  _gen_fixture 10  "$BATS_FILE_TMPDIR/f10.yaml"  "$BATS_FILE_TMPDIR/template.yaml" || return 1
  _gen_fixture 200 "$BATS_FILE_TMPDIR/f200.yaml" "$BATS_FILE_TMPDIR/template.yaml" || return 1

  # Sweep guards — fixture entry counts must be correct
  [ "$("$REAL_YQ" '.audit | length' "$BATS_FILE_TMPDIR/f3.yaml")" -eq 3 ]   || return 1
  [ "$("$REAL_YQ" '.audit | length' "$BATS_FILE_TMPDIR/f10.yaml")" -eq 10 ]  || return 1
  [ "$("$REAL_YQ" '.audit | length' "$BATS_FILE_TMPDIR/f200.yaml")" -eq 200 ] || return 1

  # Race-free yq counting shim — one line per call, count with wc -l
  mkdir -p "$BATS_FILE_TMPDIR/shim" || return 1
  cat > "$BATS_FILE_TMPDIR/shim/yq" <<EOF || return 1
#!/bin/bash
echo . >> "\$YQ_COUNT_FILE"
[ -n "\${YQ_ARGS_LOG:-}" ] && printf '%s\n' "\$*" >> "\$YQ_ARGS_LOG"
exec "$REAL_YQ" "\$@"
EOF
  chmod +x "$BATS_FILE_TMPDIR/shim/yq" || return 1

  # Fake perl shim — fails -MDigest::SHA*, passes everything else
  mkdir -p "$BATS_FILE_TMPDIR/noperlsha" || return 1
  cat > "$BATS_FILE_TMPDIR/noperlsha/perl" <<EOF || return 1
#!/bin/bash
for a in "\$@"; do
  case "\$a" in -MDigest::SHA*) echo "Can't locate Digest/SHA.pm" >&2; exit 2;; esac
done
exec "$REAL_PERL" "\$@"
EOF
  chmod +x "$BATS_FILE_TMPDIR/noperlsha/perl" || return 1
}

# _need_chain_fixtures — guard for tests that depend on setup_file fixtures.
# Fails (never skips) with a clear diagnostic when fixtures are unavailable.
_need_chain_fixtures() {
  [ "${_CHAIN_FIXTURES_OK:-}" = 1 ] || \
    fail "chain fixtures unavailable: setup_file fixture generation failed"
}

setup_file() {
  _litter_snapshot_before
  export REAL_YQ REAL_PERL
  REAL_YQ="$(command -v yq)"
  REAL_PERL="$(command -v perl)"

  if _chain_setup_generate; then
    export _CHAIN_FIXTURES_OK=1
  fi
}

# ---------------------------------------------------------------------------
# #1 — 200-entry mutation completes within wall-clock bound
# ---------------------------------------------------------------------------

# bats test_tags=hardware-dependent
@test "200-entry mutation completes within wall-clock bound" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"

  local t0 t1
  t0="$(_ms)"
  run "$SCRIPT" transition --to review --actor t
  t1="$(_ms)"
  [ "$status" -eq 0 ] || fail "transition failed: $output"

  echo "# elapsed_ms=$((t1 - t0))" >&3
  local bound=5000
  [ "${GAIA_TIMING_STRICT:-0}" = 1 ] && bound=2000
  [ $((t1 - t0)) -lt "$bound" ] || \
    fail "wall-clock $((t1 - t0)) ms exceeds bound ${bound} ms"
}

# ---------------------------------------------------------------------------
# #2 — yq invocation count does not grow with entry count
# ---------------------------------------------------------------------------

@test "yq invocation count does not grow with entry count" {
  assert_script_exists
  _need_chain_fixtures
  perl -MDigest::SHA -e1 || fail "Digest::SHA missing — cannot test fast path"

  cp "$BATS_FILE_TMPDIR/f10.yaml" "$RECORD"
  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/c10"
  : > "$YQ_COUNT_FILE"
  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" transition --to review --actor t
  [ "$status" -eq 0 ] || fail "10-entry transition failed: $output"
  local c10
  c10="$(wc -l < "$YQ_COUNT_FILE" | tr -d ' ')"

  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"
  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/c200"
  : > "$YQ_COUNT_FILE"
  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" transition --to review --actor t
  [ "$status" -eq 0 ] || fail "200-entry transition failed: $output"
  local c200
  c200="$(wc -l < "$YQ_COUNT_FILE" | tr -d ' ')"

  echo "# c10=$c10 c200=$c200" >&3
  [ "$c10" -gt 0 ] || fail "c10 is zero — shim not on PATH?"
  [ "$c200" -le $((2 * c10)) ] || \
    fail "yq count ratio too high: c200=$c200 > 2*c10=$((2 * c10))"
}

# ---------------------------------------------------------------------------
# #3 — tampered audit entry detected on mutating verb
# ---------------------------------------------------------------------------

@test "tampered audit entry detected on mutating verb" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$RECORD"

  # Tamper audit[5] field value, THEN capture state
  yq -i '.audit[5].actor = "tampered"' "$RECORD"
  capture_record_state "$RECORD"

  # Compute the expected digest: canonical form of tampered entry + previous digest
  local prev_digest canonical expected_digest found_digest
  prev_digest="$(yq -r '.audit[4]._digest' "$RECORD")"
  canonical="$(yq -o=json -I=0 '.audit[5] | sort_keys(..) | del(._digest)' "$RECORD")"
  expected_digest="$(printf '%s\n%s' "$canonical" "$prev_digest" | _sha256_stdin)"
  found_digest="$(yq -r '.audit[5]._digest' "$RECORD")"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on tampered entry"
  [[ "$output" == *"integrity failure — digest chain broken at audit[5]"* ]] || \
    fail "expected digest-chain diagnostic for audit[5], got: $output"
  [[ "$output" == *"expected ${expected_digest}, found ${found_digest}"* ]] || \
    fail "expected exact hex 'expected ${expected_digest}, found ${found_digest}', got: $output"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

# ---------------------------------------------------------------------------
# #4 — reordered audit entries detected on mutating verb
# ---------------------------------------------------------------------------

@test "reordered audit entries detected on mutating verb" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$RECORD"

  # Swap audit[3] and audit[4], THEN capture state
  yq -i '.audit[3] as $a | .audit[3] = .audit[4] | .audit[4] = $a' "$RECORD"
  capture_record_state "$RECORD"

  # Compute expected digest for index 3 after reorder
  local prev_digest canonical expected_digest found_digest
  prev_digest="$(yq -r '.audit[2]._digest' "$RECORD")"
  canonical="$(yq -o=json -I=0 '.audit[3] | sort_keys(..) | del(._digest)' "$RECORD")"
  expected_digest="$(printf '%s\n%s' "$canonical" "$prev_digest" | _sha256_stdin)"
  found_digest="$(yq -r '.audit[3]._digest' "$RECORD")"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on reordered entries"
  [[ "$output" == *"integrity failure — digest chain broken at audit[3]"* ]] || \
    fail "expected diagnostic for audit[3], got: $output"
  [[ "$output" == *"expected ${expected_digest}, found ${found_digest}"* ]] || \
    fail "expected exact hex 'expected ${expected_digest}, found ${found_digest}', got: $output"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

# ---------------------------------------------------------------------------
# #5 — deleted audit entry detected on mutating verb
# ---------------------------------------------------------------------------

@test "deleted audit entry detected on mutating verb" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$RECORD"

  # Delete audit[7] but leave audit_head.count at 10, THEN capture state
  yq -i 'del(.audit[7])' "$RECORD"
  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on deleted entry"
  [[ "$output" == *"integrity failure — audit_head.count (10) != audit length (9)"* ]] || \
    fail "expected count-mismatch diagnostic, got: $output"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

# ---------------------------------------------------------------------------
# #6 — empty-audit record succeeds, canonical pass never called
# ---------------------------------------------------------------------------

@test "empty-audit record succeeds, canonical pass never called" {
  assert_script_exists
  _need_chain_fixtures
  seed_minimal_record "draft" 1

  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/c"
  export YQ_ARGS_LOG="$BATS_TEST_TMPDIR/a"
  : > "$YQ_ARGS_LOG"

  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" transition --to review --actor t
  [ "$status" -eq 0 ] || fail "transition failed on empty audit: $output"

  # Prove shim was active (length check ran)
  grep -qF '.audit | length' "$YQ_ARGS_LOG" || \
    fail "shim log lacks '.audit | length' — shim not on PATH?"
  # Prove canonical pass never ran
  ! grep -qF '.audit[] |' "$YQ_ARGS_LOG" || \
    fail "canonical pass ran on empty audit — early return broken"
}

# ---------------------------------------------------------------------------
# #7 — single-entry audit verified and mutation succeeds
# ---------------------------------------------------------------------------

@test "single-entry audit verified and mutation succeeds" {
  assert_script_exists
  run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"
  [ "$(yq '.audit | length' "$RECORD")" -eq 1 ] || \
    fail "init should produce exactly 1 audit entry"

  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity failed: $output"
  [[ "$output" == *"integrity: ok"* ]] || fail "expected 'integrity: ok': $output"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -eq 0 ] || fail "transition failed: $output"
}

# ---------------------------------------------------------------------------
# #8 — single-entry tampered fails at index 0
# ---------------------------------------------------------------------------

@test "single-entry tampered fails at index 0" {
  assert_script_exists
  run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"

  yq -i '.audit[0].actor = "tampered"' "$RECORD"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on tampered entry"
  [[ "$output" == *"digest chain broken at audit[0]"* ]] || \
    fail "expected diagnostic for audit[0], got: $output"
}

# ---------------------------------------------------------------------------
# #9 — single-entry head-digest mismatch detected
# ---------------------------------------------------------------------------

@test "single-entry head-digest mismatch detected" {
  assert_script_exists
  run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"

  yq -i '.audit_head.last_digest = "abc"' "$RECORD"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on head-digest mismatch"
  [[ "$output" == *"audit_head.last_digest mismatch"* ]] || \
    fail "expected head-digest mismatch diagnostic, got: $output"
}

# ---------------------------------------------------------------------------
# #10 — single-entry design-state mismatch detected
# ---------------------------------------------------------------------------

@test "single-entry design-state mismatch detected" {
  assert_script_exists
  run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"

  # Tamper top-level design_state (not in audit)
  yq -i '.design_state = "review"' "$RECORD"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on design-state mismatch"
  [[ "$output" == *"integrity failure — design_state"* ]] || \
    fail "expected design-state mismatch diagnostic, got: $output"
}

# ---------------------------------------------------------------------------
# #11 — lock held for full verification, concurrent acquire fails
# ---------------------------------------------------------------------------

@test "lock held for full verification, concurrent acquire fails" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"

  GAIA_DREC_WRITE_DELAY=3 "$SCRIPT" transition --to review --actor t \
    > "$BATS_TEST_TMPDIR/bg.out" 2>&1 &
  local bg=$!
  _LOCK_TEST_BG=$bg

  # Wait for tmp file (proves lock is held) — iteration-capped to avoid hangs
  local i=0
  while ! ls "${RECORD}".tmp.* >/dev/null 2>&1; do
    i=$((i + 1))
    [ $i -lt 200 ] || fail "tmp file never appeared after 200 iterations"
    sleep 0.05
  done

  # Attempt to acquire the lock with 1 s timeout — must fail
  run bash -c "source '$SCRIPTS_DIR/lib/acquire-lock.sh'; acquire_lock '${RECORD}.lock' 1 8"
  [ "$status" -ne 0 ] || fail "concurrent acquire should fail while lock is held"

  wait "$bg" || fail "background transition failed: $(cat "$BATS_TEST_TMPDIR/bg.out")"
}

# ---------------------------------------------------------------------------
# #12 — static: chain verification inside locked subshell at correct position
# ---------------------------------------------------------------------------

@test "static: chain verification inside locked subshell at correct position" {
  assert_script_exists
  local fn_body
  fn_body="$(_extract_fn_body _locked_mutate "$SCRIPTS_DIR/design-record.sh")"

  # Exactly one acquire_lock call
  local acquire_count
  acquire_count="$(printf '%s' "$fn_body" | grep -c 'acquire_lock' || true)"
  [ "$acquire_count" -eq 1 ] || \
    fail "expected exactly 1 acquire_lock, found $acquire_count"

  # release_lock appears only on the trap line
  local release_lines
  release_lines="$(printf '%s' "$fn_body" | grep 'release_lock' | grep -v 'trap ' || true)"
  [ -z "$release_lines" ] || \
    fail "release_lock outside trap: $release_lines"

  # _verify_chain appears inside the subshell
  grep -qF '_verify_chain' <<<"$fn_body" || \
    fail "_verify_chain not found in _locked_mutate"

  # _verify_chain after acquire_lock, before "$callback"
  local verify_line acquire_line callback_line
  acquire_line="$(grep -n 'acquire_lock' <<<"$fn_body" | head -1 | cut -d: -f1)"
  verify_line="$(grep -n '_verify_chain' <<<"$fn_body" | head -1 | cut -d: -f1)"
  callback_line="$(grep -n '"$callback"' <<<"$fn_body" | head -1 | cut -d: -f1)"
  [ "$verify_line" -gt "$acquire_line" ] || \
    fail "_verify_chain (line $verify_line) not after acquire_lock (line $acquire_line)"
  [ "$verify_line" -lt "$callback_line" ] || \
    fail "_verify_chain (line $verify_line) not before callback (line $callback_line)"
}

# ---------------------------------------------------------------------------
# #13 — canonical-form parity: end-to-end on probe entries
# ---------------------------------------------------------------------------

@test "canonical-form parity: end-to-end on probe entries" {
  assert_script_exists
  _need_chain_fixtures

  # 11 probes covering quotes, backslash, tab, control chars, Unicode, emoji, entities, floats
  local probes
  probes=( 'q"q' 'b\b' $'t\tt' $'c\001c' $'d\177d' $'u\xe2\x80\xa8u' $'v\xe2\x80\xa9v' 'é' '🎨' '<>&' '1.50' )

  local p
  for p in "${probes[@]}"; do
    rm -f "$RECORD"
    run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
    [ "$status" -eq 0 ] || fail "init failed for probe [$p]: $output"

    run "$SCRIPT" transition --to review --actor "$p"
    [ "$status" -eq 0 ] || fail "transition failed for probe [$p]: $output"

    [ "$(yq '.audit[1].actor' "$RECORD")" = "$p" ] || \
      fail "actor not stored verbatim for [$p]: $(yq '.audit[1].actor' "$RECORD")"

    # Verify integrity with yq argument logging
    export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/c"
    export YQ_ARGS_LOG="$BATS_TEST_TMPDIR/a"
    : > "$YQ_ARGS_LOG"
    PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" verify-integrity
    [ "$status" -eq 0 ] || fail "verify-integrity failed for probe [$p]: $output"
    [[ "$output" == *"integrity: ok"* ]] || \
      fail "expected integrity: ok for probe [$p]: $output"

    # Assert single-call yq expression was used (fast path)
    grep -qF '.audit[] | sort_keys(..) | del(._digest)' "$YQ_ARGS_LOG" || \
      fail "single-call canonical form not used for probe [$p]"

    # Prove fast path accepted — no per-entry fallback ran
    [[ "$output" != *"per-entry fallback"* ]] || \
      fail "per-entry fallback ran — fast path did not accept probe [$p]: $output"
  done
}

# ---------------------------------------------------------------------------
# #14 — pinned test vector through verify-integrity
# ---------------------------------------------------------------------------

@test "pinned test vector through verify-integrity" {
  assert_script_exists

  # Build a single-entry record using the same fixed entry as the existing
  # pinned-vector test — known digest d7932a54...
  local pinned_digest="d7932a54181000548d611b29a22a3a74be40b5fe005aae4b38201a29fee6f213"
  seed_minimal_record "draft" 1
  yq -i ".audit = [{
    \"actor\": \"test-actor\",
    \"at\": \"2026-01-01T00:00:00Z\",
    \"design_state\": \"draft\",
    \"event\": \"state-transition\",
    \"from\": \"draft\",
    \"iteration\": 1,
    \"to\": \"review\",
    \"_digest\": \"${pinned_digest}\"
  }]" "$RECORD"
  yq -i '.audit_head.count = 1' "$RECORD"
  yq -i ".audit_head.last_digest = \"${pinned_digest}\"" "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity failed on pinned vector: $output"
  [[ "$output" == *"integrity: ok"* ]] || fail "expected integrity: ok: $output"
}

# ---------------------------------------------------------------------------
# #15 — verify-integrity on valid 200-entry record
# ---------------------------------------------------------------------------

@test "verify-integrity on valid 200-entry record" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity failed: $output"
  [[ "$output" == *"integrity: ok"* ]] || fail "expected integrity: ok: $output"
}

# ---------------------------------------------------------------------------
# #16 — verify-integrity on tampered 200-entry record
# ---------------------------------------------------------------------------

@test "verify-integrity on tampered 200-entry record" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"

  yq -i '.audit[5].actor = "tampered"' "$RECORD"

  # Compute exact expected/found hex values
  local prev_digest canonical expected_digest found_digest
  prev_digest="$(yq -r '.audit[4]._digest' "$RECORD")"
  canonical="$(yq -o=json -I=0 '.audit[5] | sort_keys(..) | del(._digest)' "$RECORD")"
  expected_digest="$(printf '%s\n%s' "$canonical" "$prev_digest" | _sha256_stdin)"
  found_digest="$(yq -r '.audit[5]._digest' "$RECORD")"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "verify-integrity should fail on tampered entry"
  [[ "$output" == *"integrity failure — digest chain broken at audit[5]"* ]] || \
    fail "expected diagnostic for audit[5], got: $output"
  [[ "$output" == *"expected ${expected_digest}, found ${found_digest}"* ]] || \
    fail "expected exact hex 'expected ${expected_digest}, found ${found_digest}', got: $output"
}

# ---------------------------------------------------------------------------
# #17 — verify-integrity on reordered 200-entry record
# ---------------------------------------------------------------------------

@test "verify-integrity on reordered 200-entry record" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"

  yq -i '.audit[3] as $a | .audit[3] = .audit[4] | .audit[4] = $a' "$RECORD"

  # Compute exact expected/found hex values for index 3 after reorder
  local prev_digest canonical expected_digest found_digest
  prev_digest="$(yq -r '.audit[2]._digest' "$RECORD")"
  canonical="$(yq -o=json -I=0 '.audit[3] | sort_keys(..) | del(._digest)' "$RECORD")"
  expected_digest="$(printf '%s\n%s' "$canonical" "$prev_digest" | _sha256_stdin)"
  found_digest="$(yq -r '.audit[3]._digest' "$RECORD")"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "verify-integrity should fail on reordered entries"
  [[ "$output" == *"integrity failure — digest chain broken at audit[3]"* ]] || \
    fail "expected diagnostic for audit[3], got: $output"
  [[ "$output" == *"expected ${expected_digest}, found ${found_digest}"* ]] || \
    fail "expected exact hex 'expected ${expected_digest}, found ${found_digest}', got: $output"
}

# ---------------------------------------------------------------------------
# #18 — verify-integrity on deleted-entry 200-entry record
# ---------------------------------------------------------------------------

@test "verify-integrity on deleted-entry 200-entry record" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f200.yaml" "$RECORD"

  yq -i 'del(.audit[7])' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "verify-integrity should fail on deleted entry"
  [[ "$output" == *"integrity failure — audit_head.count (200) != audit length (199)"* ]] || \
    fail "expected count-mismatch diagnostic, got: $output"
}

# ---------------------------------------------------------------------------
# #19 — fallback warning emitted when Digest::SHA unavailable
# ---------------------------------------------------------------------------

@test "fallback warning emitted when Digest::SHA unavailable" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"

  PATH="$BATS_FILE_TMPDIR/noperlsha:$PATH" run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity should succeed via fallback: $output"
  [[ "$output" == *"warning: perl Digest::SHA unavailable"* ]] || \
    fail "expected fallback warning, got: $output"
  [[ "$output" == *"integrity: ok"* ]] || \
    fail "expected integrity: ok via fallback: $output"
}

# ---------------------------------------------------------------------------
# #20 — fallback detects design-state tamper
# ---------------------------------------------------------------------------

@test "fallback detects design-state tamper" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"

  # Tamper top-level design_state
  yq -i '.design_state = "draft"' "$RECORD"

  PATH="$BATS_FILE_TMPDIR/noperlsha:$PATH" run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on design-state tamper via fallback"
  [[ "$output" == *"integrity failure — design_state (draft) disagrees with last audit entry (review)"* ]] || \
    fail "expected design-state diagnostic, got: $output"
  [[ "$output" == *"warning: perl Digest::SHA unavailable"* ]] || \
    fail "expected fallback warning proving fallback path ran, got: $output"
}

# ---------------------------------------------------------------------------
# #21 — JSON-encoded digest reading rejects newline in last digest
# ---------------------------------------------------------------------------

@test "JSON-encoded digest reading rejects newline in last digest" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"

  # Replace the LAST entry's _digest with <correct hex>\nX
  local good
  good="$(yq -r '.audit[2]._digest' "$RECORD")"
  G="$good" yq -i '.audit[2]._digest = strenv(G) + "\nX"' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "accepted a newline-bearing digest — JSON-encoded reading should reject it"
  [[ "$output" == *"integrity failure — digest chain broken at audit[2]"* ]] || \
    fail "expected diagnostic for audit[2], got: $output"
}

# =========================================================================
# Emptied-trail rejection — head-metadata guard on empty audit arrays
# =========================================================================

# ---------------------------------------------------------------------------
# #22 — emptied trail with non-zero head count rejects verify-integrity
# ---------------------------------------------------------------------------

@test "emptied trail with non-zero head count rejects verify-integrity" {
  assert_script_exists
  seed_minimal_record "review" 1
  yq -i '.audit = [] | .audit_head.count = 20 | .audit_head.last_digest = "abc"' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "accepted an emptied trail with non-zero head count"
  [[ "$output" == *"integrity failure — audit_head.count (20) != audit length (0)"* ]] || \
    fail "expected count-mismatch diagnostic, got: $output"
}

# ---------------------------------------------------------------------------
# #23 — emptied trail with non-empty last_digest rejects verify-integrity
# ---------------------------------------------------------------------------

@test "emptied trail with non-empty last_digest rejects verify-integrity" {
  assert_script_exists
  seed_minimal_record "review" 1
  local fake_digest
  fake_digest="$(printf 'a%.0s' {1..64})"
  yq -i '.audit = [] | .audit_head.count = 0' "$RECORD"
  D="$fake_digest" yq -i '.audit_head.last_digest = strenv(D)' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "accepted an emptied trail with non-empty last_digest"
  [[ "$output" == *"integrity failure — audit_head.last_digest mismatch"* ]] || \
    fail "expected last_digest mismatch diagnostic, got: $output"
}

# ---------------------------------------------------------------------------
# #24 — mutating verb on emptied trail rejects and leaves state unchanged
# ---------------------------------------------------------------------------

@test "mutating verb on emptied trail rejects and leaves state unchanged" {
  assert_script_exists
  seed_minimal_record "draft" 1
  yq -i '.audit = [] | .audit_head.count = 20 | .audit_head.last_digest = "abc"' "$RECORD"
  capture_record_state "$RECORD"

  run "$SCRIPT" transition --to review --actor t
  [ "$status" -ne 0 ] || fail "transition should fail on emptied trail"
  [[ "$output" == *"integrity failure — audit_head.count (20) != audit length (0)"* ]] || \
    fail "expected count-mismatch diagnostic, got: $output"
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

# ---------------------------------------------------------------------------
# #25 — legacy fallback rejects emptied trail directly
# ---------------------------------------------------------------------------

@test "legacy fallback rejects emptied trail directly" {
  assert_script_exists
  seed_minimal_record "review" 1
  yq -i '.audit = [] | .audit_head.count = 20 | .audit_head.last_digest = "abc"' "$RECORD"

  # Source the script to call _verify_chain_legacy directly.
  # Needs a sibling lib/acquire-lock.sh for the source to succeed.
  local src_dir="$BATS_TEST_TMPDIR/src"
  mkdir -p "$src_dir/lib"
  cp "$SCRIPTS_DIR/design-record.sh" "$src_dir/design-record.sh"
  cp "$SCRIPTS_DIR/lib/acquire-lock.sh" "$src_dir/lib/acquire-lock.sh"

  run bash -c "
    set -euo pipefail
    source '$src_dir/design-record.sh'
    _verify_chain_legacy '$RECORD'
  "
  [ "$status" -ne 0 ] || fail "legacy fallback accepted emptied trail"
  [[ "$output" == *"integrity failure — audit_head.count (20) != audit length (0)"* ]] || \
    fail "expected count-mismatch diagnostic from legacy path, got: $output"
}

# ---------------------------------------------------------------------------
# #26 — legitimate empty record with absent audit_head succeeds
# ---------------------------------------------------------------------------

@test "legitimate empty record with absent audit_head succeeds" {
  assert_script_exists
  seed_minimal_record "draft" 1
  yq -i '.audit = [] | del(.audit_head)' "$RECORD"

  run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity failed on legitimate empty record: $output"
  [[ "$output" == *"integrity: ok"* ]] || fail "expected integrity: ok, got: $output"
}

# ---------------------------------------------------------------------------
# #27 — mutant restoring unconditional early return accepts emptied trail
# ---------------------------------------------------------------------------

@test "mutant restoring unconditional early return accepts emptied trail" {
  assert_script_exists
  seed_minimal_record "review" 1
  yq -i '.audit = [] | .audit_head.count = 20 | .audit_head.last_digest = "abc"' "$RECORD"

  # Create a mutant that restores the old unconditional early return.
  # The sed targets the FIXED pattern (_check_empty_head guard). On unfixed
  # code the pattern does not match, so the mutant is an identical copy and
  # the first assertion passes vacuously — the test still fails at the
  # real-code assertion (proving the fix is missing). After GREEN the sed
  # matches, the mutant genuinely diverges, and both assertions are load-bearing.
  local mut_dir="$BATS_TEST_TMPDIR/mutant"
  mkdir -p "$mut_dir/lib"
  cp "$SCRIPTS_DIR/lib/acquire-lock.sh" "$mut_dir/lib/acquire-lock.sh"

  sed 's/\[ "\$count" -gt 0 \] || { _check_empty_head "\$file"; return 0; }/[ "$count" -gt 0 ] || return 0/' \
    "$SCRIPTS_DIR/design-record.sh" > "$mut_dir/design-record.sh"
  chmod +x "$mut_dir/design-record.sh"

  # Guard: after the fix is in, the sed MUST have changed something.
  # On unfixed code this guard is skipped (diff returns 0 = identical).
  if ! diff -q "$SCRIPTS_DIR/design-record.sh" "$mut_dir/design-record.sh" >/dev/null 2>&1; then
    # Files differ — the sed matched, so the mutant is real.
    # Verify the mutant still has the unconditional early return.
    grep -q '\[ "\$count" -gt 0 \] || return 0' "$mut_dir/design-record.sh" || \
      fail "mutant sed did not restore the unconditional early return"
  fi

  # Mutant should accept the emptied trail (the old bug)
  run bash -c "
    set -euo pipefail
    source '$mut_dir/design-record.sh'
    _verify_chain '$RECORD'
  "
  [ "$status" -eq 0 ] || fail "mutant should accept emptied trail (old behavior), got status=$status: $output"

  # Real code should reject it
  local real_dir="$BATS_TEST_TMPDIR/real"
  mkdir -p "$real_dir/lib"
  cp "$SCRIPTS_DIR/design-record.sh" "$real_dir/design-record.sh"
  cp "$SCRIPTS_DIR/lib/acquire-lock.sh" "$real_dir/lib/acquire-lock.sh"

  run bash -c "
    set -euo pipefail
    source '$real_dir/design-record.sh'
    _verify_chain '$RECORD'
  "
  [ "$status" -ne 0 ] || fail "real code should reject emptied trail"
}

# =========================================================================
# Exact digest assertions — mutant kill tests for swapped/duplicated hex values
# =========================================================================

# ---------------------------------------------------------------------------
# #28 — swapped expected/found digests caught by tamper test
# ---------------------------------------------------------------------------

@test "swapped expected/found digests caught by tamper test" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$RECORD"
  yq -i '.audit[5].actor = "tampered"' "$RECORD"

  # Compute expected and found digests independently
  local prev_digest canonical expected_digest found_digest
  prev_digest="$(yq -r '.audit[4]._digest' "$RECORD")"
  canonical="$(yq -o=json -I=0 '.audit[5] | sort_keys(..) | del(._digest)' "$RECORD")"
  expected_digest="$(printf '%s\n%s' "$canonical" "$prev_digest" | _sha256_stdin)"
  found_digest="$(yq -r '.audit[5]._digest' "$RECORD")"

  # Sanity: the two digests must differ (tampered entry changes the expected)
  [ "$expected_digest" != "$found_digest" ] || \
    fail "expected_digest == found_digest — tamper did not change the entry"

  # Run verify-integrity and capture output
  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "tampered record should fail integrity check"

  # The output MUST show expected then found in the correct order.
  # A swap-mutant would print "expected $found_digest, found $expected_digest"
  # which this assertion catches.
  [[ "$output" == *"expected ${expected_digest}, found ${found_digest}"* ]] || \
    fail "expected '$expected_digest', found '$found_digest' not in output (swap mutant would survive): $output"
}

# ---------------------------------------------------------------------------
# #29 — duplicated expected as found caught by tamper test
# ---------------------------------------------------------------------------

@test "duplicated expected as found caught by tamper test" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$RECORD"
  yq -i '.audit[5].actor = "tampered"' "$RECORD"

  # Compute expected and found digests independently
  local prev_digest canonical expected_digest found_digest
  prev_digest="$(yq -r '.audit[4]._digest' "$RECORD")"
  canonical="$(yq -o=json -I=0 '.audit[5] | sort_keys(..) | del(._digest)' "$RECORD")"
  expected_digest="$(printf '%s\n%s' "$canonical" "$prev_digest" | _sha256_stdin)"
  found_digest="$(yq -r '.audit[5]._digest' "$RECORD")"

  # Sanity: the two digests must differ
  [ "$expected_digest" != "$found_digest" ] || \
    fail "expected_digest == found_digest — tamper did not change the entry"

  # Run verify-integrity and capture output
  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "tampered record should fail integrity check"

  # The output MUST contain the found_digest (the stored original).
  # A duplicate-expected mutant would print expected_digest twice:
  #   "expected $expected_digest, found $expected_digest"
  # so it would NOT contain found_digest in the "found" position.
  [[ "$output" == *"found ${found_digest}"* ]] || \
    fail "found_digest '$found_digest' missing from output (duplicate mutant would survive): $output"

  # Double-check: expected_digest must also be present as "expected"
  [[ "$output" == *"expected ${expected_digest}"* ]] || \
    fail "expected_digest '$expected_digest' missing from output: $output"
}

# =========================================================================
# Newline-in-digest and fallback tests — JSON-encoded digest reading
# =========================================================================

# ---------------------------------------------------------------------------
# #30a — newline in last digest of 320 entries: fast-path call-count proof
# ---------------------------------------------------------------------------

@test "newline in last digest of 320 entries detected by fast path" {
  assert_script_exists
  _need_chain_fixtures
  perl -MDigest::SHA -e1 || fail "Digest::SHA missing — cannot test fast path"

  # Generate 320-entry fixture
  _gen_fixture 320 "$BATS_TEST_TMPDIR/f320.yaml" "$BATS_FILE_TMPDIR/template.yaml"

  # Inject newline into LAST entry's digest only
  local good
  good="$(yq -r '.audit[319]._digest' "$BATS_TEST_TMPDIR/f320.yaml")"

  # Baseline: 10-entry run with newline-bearing last digest
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$BATS_TEST_TMPDIR/f10_tmp.yaml"
  local good10
  good10="$(yq -r '.audit[9]._digest' "$BATS_TEST_TMPDIR/f10_tmp.yaml")"
  G="$good10" yq -i '.audit[9]._digest = strenv(G) + "\nX"' "$BATS_TEST_TMPDIR/f10_tmp.yaml"
  cp "$BATS_TEST_TMPDIR/f10_tmp.yaml" "$RECORD"
  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/c10"
  : > "$YQ_COUNT_FILE"
  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" verify-integrity
  local c10
  c10="$(wc -l < "$YQ_COUNT_FILE" | tr -d ' ')"

  # 320-entry run with newline-bearing last digest
  cp "$BATS_TEST_TMPDIR/f320.yaml" "$RECORD"
  G="$good" yq -i '.audit[319]._digest = strenv(G) + "\nX"' "$RECORD"
  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/c320"
  : > "$YQ_COUNT_FILE"
  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" verify-integrity
  local c320
  c320="$(wc -l < "$YQ_COUNT_FILE" | tr -d ' ')"

  echo "# c10=$c10 c320=$c320 status=$status" >&3

  [ "$status" -ne 0 ] || fail "accepted a newline-bearing digest in 320-entry record"
  [[ "$output" == *"integrity failure — digest chain broken at audit[319]"* ]] || \
    fail "expected diagnostic for audit[319], got: $output"

  # Fallback warning must be ABSENT (proves the fast path handled it)
  [[ "$output" != *"fast-path verification failed"* ]] || \
    fail "fallback warning present — fast path did not handle the newline: $output"

  # yq call count must be O(1) — at most 2x the 10-entry count
  [ "$c10" -gt 0 ] || fail "c10 is zero — shim not on PATH?"
  [ "$c320" -le $((2 * c10)) ] || \
    fail "yq count ratio too high: c320=$c320 > 2*c10=$((2 * c10))"
}

# ---------------------------------------------------------------------------
# #30b — newline in last digest of 320 entries: wall-clock bound
# ---------------------------------------------------------------------------

# bats test_tags=hardware-dependent
@test "newline in last digest of 320 entries completes within wall-clock bound" {
  assert_script_exists
  _need_chain_fixtures
  perl -MDigest::SHA -e1 || fail "Digest::SHA missing — cannot test fast path"

  # Generate 320-entry fixture with newline in last digest
  _gen_fixture 320 "$BATS_TEST_TMPDIR/f320.yaml" "$BATS_FILE_TMPDIR/template.yaml"
  cp "$BATS_TEST_TMPDIR/f320.yaml" "$RECORD"
  local good
  good="$(yq -r '.audit[319]._digest' "$RECORD")"
  G="$good" yq -i '.audit[319]._digest = strenv(G) + "\nX"' "$RECORD"

  local t0 t1
  t0="$(_ms)"
  run "$SCRIPT" verify-integrity
  t1="$(_ms)"

  echo "# elapsed_ms=$((t1 - t0)) status=$status" >&3

  [ "$status" -ne 0 ] || fail "accepted a newline-bearing digest in 320-entry record"
  [ $((t1 - t0)) -lt 10000 ] || \
    fail "wall-clock $((t1 - t0)) ms exceeds 10 s bound"
}

# ---------------------------------------------------------------------------
# #31 — forced fast-path failure prints the fallback warning and still verifies
# ---------------------------------------------------------------------------

@test "forced fast-path failure prints the fallback warning and still verifies" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"

  # Create a yq shim that appends an extra line when reading digests,
  # corrupting the line count seen by perl (which exits 4).
  mkdir -p "$BATS_TEST_TMPDIR/shimx"
  cat > "$BATS_TEST_TMPDIR/shimx/yq" <<SHIMEOF
#!/bin/bash
case "\$*" in *'.audit[]._digest'*) "$REAL_YQ" "\$@"; rc=\$?; echo extra; exit \$rc;; esac
exec "$REAL_YQ" "\$@"
SHIMEOF
  chmod +x "$BATS_TEST_TMPDIR/shimx/yq"

  PATH="$BATS_TEST_TMPDIR/shimx:$PATH" run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity should succeed via fallback: $output"
  [[ "$output" == *"fast-path verification failed"* ]] || \
    fail "fallback warning missing: $output"
  [[ "$output" == *"per-entry fallback"* ]] || \
    fail "expected 'per-entry fallback' in warning: $output"
  [[ "$output" == *"integrity: ok"* ]] || \
    fail "expected integrity: ok via fallback: $output"
}

# ---------------------------------------------------------------------------
# #32 — missing JSON::PP triggers per-entry fallback
# ---------------------------------------------------------------------------

@test "missing JSON::PP triggers per-entry fallback" {
  assert_script_exists
  _need_chain_fixtures
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"

  # Create a perl shim that fails -MJSON::PP but passes everything else
  mkdir -p "$BATS_TEST_TMPDIR/nojson"
  cat > "$BATS_TEST_TMPDIR/nojson/perl" <<SHIMEOF
#!/bin/bash
for a in "\$@"; do
  case "\$a" in -MJSON::PP*) echo "Can't locate JSON/PP.pm in @INC" >&2; exit 2;; esac
done
exec "$REAL_PERL" "\$@"
SHIMEOF
  chmod +x "$BATS_TEST_TMPDIR/nojson/perl"

  PATH="$BATS_TEST_TMPDIR/nojson:$PATH" run "$SCRIPT" verify-integrity
  [ "$status" -eq 0 ] || fail "verify-integrity should succeed via fallback: $output"
  [[ "$output" == *"perl JSON::PP unavailable"* ]] || \
    fail "expected JSON::PP-specific warning, got: $output"
  [[ "$output" == *"integrity: ok"* ]] || \
    fail "expected integrity: ok via fallback: $output"
}


# =========================================================================
# Nested / non-string digest rejection — fast path handles without fallback
# =========================================================================

# _write_nested_json DEPTH OUT — write a JSON array nested to DEPTH levels.
# e.g. DEPTH=3 → [[[1]]]  — written to OUT as a file (for yq load()).
_write_nested_json() {
  local depth="$1" out="$2"
  perl -e 'print "[" x $ARGV[0] . "1" . "]" x $ARGV[0] . "\n"' "$depth" > "$out"
}

# ---------------------------------------------------------------------------
# #33 — deeply nested array digest (>512 levels) in 320-entry record:
#       rejected at the right index with constant yq call count, no fallback.
#       The digest is stored as a NATIVE YAML sequence (not a string) so yq
#       emits it as raw JSON and perl must handle the decode failure.
# ---------------------------------------------------------------------------

@test "deeply nested array digest in 320-entry record detected by fast path" {
  assert_script_exists
  _need_chain_fixtures
  perl -MDigest::SHA -e1 || fail "Digest::SHA missing — cannot test fast path"

  # Generate 320-entry fixture
  _gen_fixture 320 "$BATS_TEST_TMPDIR/f320_nested.yaml" "$BATS_FILE_TMPDIR/template.yaml"

  # Build a >512-deep nested JSON array file (for yq load())
  local nested_file="$BATS_TEST_TMPDIR/nested-600.json"
  _write_nested_json 600 "$nested_file"

  # Replace LAST entry's _digest with a NATIVE array (not a string)
  NFILE="$nested_file" yq -i '.audit[319]._digest = load(strenv(NFILE))' \
    "$BATS_TEST_TMPDIR/f320_nested.yaml"

  # Baseline: 10-entry run with nested native digest in last entry
  cp "$BATS_FILE_TMPDIR/f10.yaml" "$BATS_TEST_TMPDIR/f10_nested.yaml"
  NFILE="$nested_file" yq -i '.audit[9]._digest = load(strenv(NFILE))' \
    "$BATS_TEST_TMPDIR/f10_nested.yaml"
  cp "$BATS_TEST_TMPDIR/f10_nested.yaml" "$RECORD"
  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/cn10"
  : > "$YQ_COUNT_FILE"
  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" verify-integrity
  local cn10
  cn10="$(wc -l < "$YQ_COUNT_FILE" | tr -d ' ')"

  # 320-entry run with nested native digest in last entry
  cp "$BATS_TEST_TMPDIR/f320_nested.yaml" "$RECORD"
  export YQ_COUNT_FILE="$BATS_TEST_TMPDIR/cn320"
  : > "$YQ_COUNT_FILE"
  PATH="$BATS_FILE_TMPDIR/shim:$PATH" run "$SCRIPT" verify-integrity
  local cn320
  cn320="$(wc -l < "$YQ_COUNT_FILE" | tr -d ' ')"

  echo "# cn10=$cn10 cn320=$cn320 status=$status" >&3

  [ "$status" -ne 0 ] || fail "accepted a nested-array digest in 320-entry record"
  [[ "$output" == *"integrity failure — digest chain broken at audit[319]"* ]] || \
    fail "expected diagnostic for audit[319], got: $output"

  # Fallback warning must be ABSENT (proves the fast path handled it)
  [[ "$output" != *"fast-path verification failed"* ]] || \
    fail "fallback warning present — fast path did not handle the nested digest: $output"
  [[ "$output" != *"per-entry fallback"* ]] || \
    fail "per-entry fallback triggered — fast path should handle nested digests: $output"

  # yq call count must be O(1) — at most 2x the 10-entry count
  [ "$cn10" -gt 0 ] || fail "cn10 is zero — shim not on PATH?"
  [ "$cn320" -le $((2 * cn10)) ] || \
    fail "yq count ratio too high: cn320=$cn320 > 2*cn10=$((2 * cn10))"
}

# ---------------------------------------------------------------------------
# #34 — nested map digest in a small record: rejected at the right index.
#       The digest is stored as a NATIVE YAML map (not a string).
# ---------------------------------------------------------------------------

@test "nested map digest in a small record rejected at the right index" {
  assert_script_exists
  _need_chain_fixtures
  perl -MDigest::SHA -e1 || fail "Digest::SHA missing — cannot test fast path"
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"

  # Replace audit[1]._digest with a native YAML map (not a string).
  # Using a yq expression to create a map structure directly.
  yq -i '.audit[1]._digest = {"a": {"b": "c"}}' "$RECORD"
  # Verify it's a native map, not a string
  [ "$(yq '.audit[1]._digest | tag' "$RECORD")" = "!!map" ] || \
    fail "fixture setup: _digest is not a native map"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "accepted a nested-map digest"
  [[ "$output" == *"integrity failure — digest chain broken at audit[1]"* ]] || \
    fail "expected diagnostic for audit[1], got: $output"

  # Must NOT fall back to per-entry path
  [[ "$output" != *"fast-path verification failed"* ]] || \
    fail "fallback warning present — fast path should handle map digests: $output"
  [[ "$output" != *"per-entry fallback"* ]] || \
    fail "per-entry fallback triggered for map digest: $output"
}

# ---------------------------------------------------------------------------
# #35 — numeric and boolean digests in a small record: rejected at the right
#       index. These are native YAML scalars (not strings).
# ---------------------------------------------------------------------------

@test "numeric and boolean digests rejected at the right index" {
  assert_script_exists
  _need_chain_fixtures
  perl -MDigest::SHA -e1 || fail "Digest::SHA missing — cannot test fast path"

  # Numeric digest at audit[1] — yq writes it as a native number
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"
  yq -i '.audit[1]._digest = 42' "$RECORD"
  # Verify it's a native int, not a string
  [ "$(yq '.audit[1]._digest | tag' "$RECORD")" = "!!int" ] || \
    fail "fixture setup: _digest is not a native int"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "accepted a numeric digest"
  [[ "$output" == *"integrity failure — digest chain broken at audit[1]"* ]] || \
    fail "expected diagnostic for audit[1] with numeric digest, got: $output"
  [[ "$output" != *"fast-path verification failed"* ]] || \
    fail "fallback warning present for numeric digest: $output"

  # Boolean digest at audit[2] — yq writes it as a native bool
  cp "$BATS_FILE_TMPDIR/f3.yaml" "$RECORD"
  yq -i '.audit[2]._digest = true' "$RECORD"
  [ "$(yq '.audit[2]._digest | tag' "$RECORD")" = "!!bool" ] || \
    fail "fixture setup: _digest is not a native bool"

  run "$SCRIPT" verify-integrity
  [ "$status" -ne 0 ] || fail "accepted a boolean digest"
  [[ "$output" == *"integrity failure — digest chain broken at audit[2]"* ]] || \
    fail "expected diagnostic for audit[2] with boolean digest, got: $output"
  [[ "$output" != *"fast-path verification failed"* ]] || \
    fail "fallback warning present for boolean digest: $output"
}


# =========================================================================
# Schema: surface enum and audit events for rebind / force-iteration
# =========================================================================

@test "schema: surface enum includes both designsync and artifact" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  local surface_enum
  surface_enum="$(jq -r '.properties.design_system_project.oneOf[1].properties.surface.enum | sort | join(",")' "$SCHEMA")"
  [ "$surface_enum" = "artifact,designsync" ] || \
    fail "expected surface enum [artifact, designsync], got: $surface_enum"
}

@test "schema: record with unknown surface value is rejected by real validator" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  # Build a minimal schema-valid record, then inject an invalid surface value
  # and validate through the production schema-validation pipeline.
  assert_script_exists
  run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"
  # Set the ds project block with an invalid surface
  yq -i '.design_system_project = {"reference":"ds-ref","type":"design-system","surface":"unknown","discovered_via":"project-artifacts"}' "$RECORD"

  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot validate"
  [ "$status" -ne 0 ] || fail "record with surface 'unknown' should be rejected by schema"
}

@test "schema: record with surface artifact passes real validator" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  # Build a record via the real writer so it is baseline-valid, then set a
  # valid surface value and confirm the validator accepts it.
  assert_script_exists
  run "$SCRIPT" init --reference "test-ref" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init failed: $output"
  yq -i '.design_system_project = {"reference":"ds-ref","type":"design-system","surface":"artifact","discovered_via":"project-artifacts"}' "$RECORD"

  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot validate"
  [ "$status" -eq 0 ] || fail "record with surface 'artifact' should pass schema: $output"
}

@test "schema: audit event enum includes rebind and force-iteration-override" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  local events
  events="$(jq -r '.properties.audit.items.properties.event.enum | join(",")' "$SCHEMA")"
  [[ "$events" == *"rebind"* ]] || fail "audit event enum missing rebind, got: $events"
  [[ "$events" == *"force-iteration-override"* ]] || fail "audit event enum missing force-iteration-override, got: $events"
}

@test "schema: audit entry declares old_reference and new_reference properties" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  local has_old has_new
  has_old="$(jq '.properties.audit.items.properties | has("old_reference")' "$SCHEMA")"
  has_new="$(jq '.properties.audit.items.properties | has("new_reference")' "$SCHEMA")"
  [ "$has_old" = "true" ] || fail "audit entry missing old_reference property"
  [ "$has_new" = "true" ] || fail "audit entry missing new_reference property"
}

@test "schema: design_system_project discovered_via enum includes rebind" {
  [ -f "$SCHEMA" ] || fail "design-record.schema.json does not exist"

  local dv_enum
  dv_enum="$(jq -r '.properties.design_system_project.oneOf[1].properties.discovered_via.enum | join(",")' "$SCHEMA")"
  [[ "$dv_enum" == *"rebind"* ]] || fail "discovered_via enum missing rebind, got: $dv_enum"
}


# =========================================================================
# Force-iteration guard on stale-to-review
# =========================================================================

@test "force-iteration: stale-to-review without flag is refused" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia

  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -ne 0 ] || fail "stale-to-review should be refused without --force-iteration"
  [[ "$output" == *"stale-to-review requires --force-iteration"* ]] || \
    fail "expected force-iteration diagnostic, got: $output"
}

@test "force-iteration: 9-char reason is refused" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia

  run "$SCRIPT" transition --to review --actor ci --force-iteration "nine char"
  [ "$status" -ne 0 ] || fail "9-char reason should be refused"
  [[ "$output" == *"10 characters"* ]] || \
    fail "expected minimum-length diagnostic, got: $output"
}

@test "force-iteration: exactly 10-char reason is accepted" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia

  run "$SCRIPT" transition --to review --actor ci --force-iteration "ten chars!"
  [ "$status" -eq 0 ] || fail "10-char reason should be accepted: $output"

  local state
  state="$(yq '.design_state' "$RECORD")"
  [ "$state" = "review" ] || fail "expected review state, got: $state"
}

@test "force-iteration: valid reason bumps iteration and produces two audit entries" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia

  local pre_iter
  pre_iter="$(yq '.iteration' "$RECORD")"

  run "$SCRIPT" transition --to review --actor ci --force-iteration "design was updated after stale"
  [ "$status" -eq 0 ] || fail "transition with valid force-iteration failed: $output"

  local post_iter
  post_iter="$(yq '.iteration' "$RECORD")"
  [ "$post_iter" -gt "$pre_iter" ] || fail "iteration should have bumped"

  # Two audit entries: state-transition then force-iteration-override
  local count
  count="$(yq '.audit | length' "$RECORD")"
  [ "$count" -eq 2 ] || fail "expected 2 audit entries, got $count"

  local first_event second_event
  first_event="$(yq '.audit[0].event' "$RECORD")"
  second_event="$(yq '.audit[1].event' "$RECORD")"
  [ "$first_event" = "state-transition" ] || fail "first audit entry should be state-transition, got: $first_event"
  [ "$second_event" = "force-iteration-override" ] || fail "second audit entry should be force-iteration-override, got: $second_event"

  local reason
  reason="$(yq '.audit[1].reason' "$RECORD")"
  [[ "$reason" == *"design was updated after stale"* ]] || \
    fail "force-iteration-override entry should contain the reason, got: $reason"
}

@test "force-iteration: draft-to-review without flag still succeeds" {
  assert_script_exists
  seed_minimal_record "draft" 1
  seed_roster_gaia

  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ] || fail "draft-to-review should not need --force-iteration: $output"
}


# =========================================================================
# Null-iteration guard (stale-to-review with malformed iteration)
# =========================================================================

@test "null-iteration: yaml null iteration treated as 0 before bump" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia
  # Overwrite iteration to null
  yq -i '.iteration = null' "$RECORD"

  run "$SCRIPT" transition --to review --actor ci --force-iteration "design updated: null iteration test"
  [ "$status" -eq 0 ] || fail "null iteration stale-to-review should succeed: $output"

  local iter
  iter="$(yq '.iteration' "$RECORD")"
  [ "$iter" -eq 1 ] || fail "iteration should be 1 after null->bump, got: $iter"
}

@test "null-iteration: missing iteration key treated as 0 before bump" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia
  # Remove iteration key entirely
  yq -i 'del(.iteration)' "$RECORD"

  run "$SCRIPT" transition --to review --actor ci --force-iteration "design updated: missing iteration test"
  [ "$status" -eq 0 ] || fail "missing iteration stale-to-review should succeed: $output"

  local iter
  iter="$(yq '.iteration' "$RECORD")"
  [ "$iter" -eq 1 ] || fail "iteration should be 1 after missing->bump, got: $iter"
}

@test "null-iteration: literal string null treated as 0 before bump" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia
  # Write the literal string "null" (not yaml null)
  _V="null" yq -i '.iteration = strenv(_V)' "$RECORD"

  run "$SCRIPT" transition --to review --actor ci --force-iteration "design updated: string null test"
  [ "$status" -eq 0 ] || fail "string-null iteration stale-to-review should succeed: $output"

  local iter
  iter="$(yq '.iteration' "$RECORD")"
  [ "$iter" -eq 1 ] || fail "iteration should be 1 after string-null->bump, got: $iter"
}

@test "null-iteration: non-integer garbage abc is refused with clear diagnostic" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia
  # Write non-integer garbage
  _V="abc" yq -i '.iteration = strenv(_V)' "$RECORD"

  run "$SCRIPT" transition --to review --actor ci --force-iteration "design updated: garbage iteration test"
  [ "$status" -ne 0 ] || fail "non-integer iteration should be refused"
  # Should produce a clear diagnostic, not an arithmetic crash
  [[ "$output" != *"unbound variable"* ]] || fail "should not crash with unbound variable"
  # The diagnostic must specifically mention the non-integer iteration value,
  # not just the word "iteration" appearing in a flag name
  [[ "$output" == *"non-integer"* ]] || [[ "$output" == *"invalid iteration"* ]] || \
    [[ "$output" == *"not a valid"* ]] || [[ "$output" == *"abc"* ]] || \
    fail "diagnostic should name the malformed iteration value, got: $output"
}


# =========================================================================
# Rebind verb
# =========================================================================

# Helper: seed a v2 record suitable for rebind tests.
# Creates a full state-machine record (review state) with both project refs.
_seed_rebind_record() {
  local state="${1:-draft}" ds_ref="${2:-https://ds.example.com/project/ds-123}"
  local pd_ref="${3:-https://claude.ai/artifact/pd-456}"
  mkdir -p "$STATE_DIR"
  cat > "$RECORD" <<EOF
schema_version: "2.0"
applicability: applicable
design_state: "$state"
iteration: 1
project:
  reference: "$ds_ref"
  discovered_via: "created"
  questionnaire_record: ".gaia/artifacts/planning-artifacts/ux-design/design-questionnaire.md"
design_system_project:
  reference: "$ds_ref"
  type: "design-system"
  surface: "designsync"
  discovered_via: "project-artifacts"
product_design_project:
  reference: "$pd_ref"
  type: "design"
  surface: "artifact"
  discovered_via: "project-artifacts"
reviews: []
approvals: []
overrides: []
audit: []
audit_head:
  count: 0
  last_digest: ""
EOF
  seed_roster_gaia
}

@test "rebind: dry-run prints plan without mutation" {
  assert_script_exists
  _seed_rebind_record "draft"

  capture_record_state "$RECORD"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --dry-run
  [ "$status" -eq 0 ] || fail "rebind dry-run should succeed: $output"

  # Assert the exact old_reference and new_reference lines are distinct values
  [[ "$output" == *"old_reference: https://ds.example.com/project/ds-123"* ]] || \
    fail "dry-run should print old_reference line with the original ds reference"
  [[ "$output" == *"new_reference: https://claude.ai/artifact/new-ds-789"* ]] || \
    fail "dry-run should print new_reference line with the target reference"
  [[ "$output" == *"old_surface:   designsync"* ]] || fail "dry-run should print old surface"
  [[ "$output" == *"new_surface:   artifact"* ]] || fail "dry-run should print exact new_surface line"

  # Record must not be mutated
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "rebind: execute changes reference, surface, state, and appends audit" {
  assert_script_exists
  _seed_rebind_record "draft"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --execute --actor "test-rebind-actor"
  [ "$status" -eq 0 ] || fail "rebind execute should succeed: $output"

  # Reference changed
  local ds_ref
  ds_ref="$(yq '.design_system_project.reference' "$RECORD")"
  [ "$ds_ref" = "https://claude.ai/artifact/new-ds-789" ] || fail "ds reference should be updated, got: $ds_ref"

  # Surface changed to artifact
  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "artifact" ] || fail "surface should be artifact, got: $surface"

  # discovered_via set to rebind
  local dv
  dv="$(yq '.design_system_project.discovered_via' "$RECORD")"
  [ "$dv" = "rebind" ] || fail "discovered_via should be rebind, got: $dv"

  # Legacy project.reference mirrored
  local legacy_ref
  legacy_ref="$(yq '.project.reference' "$RECORD")"
  [ "$legacy_ref" = "https://claude.ai/artifact/new-ds-789" ] || fail "legacy project.reference should be mirrored, got: $legacy_ref"

  # State transitions to stale
  local state
  state="$(yq '.design_state' "$RECORD")"
  [ "$state" = "stale" ] || fail "state should be stale after rebind, got: $state"

  # Audit entry with event rebind
  local last_event
  last_event="$(yq '.audit[-1].event' "$RECORD")"
  [ "$last_event" = "rebind" ] || fail "last audit event should be rebind, got: $last_event"

  # Audit entry has old_reference and new_reference
  local old_ref new_ref
  old_ref="$(yq '.audit[-1].old_reference' "$RECORD")"
  new_ref="$(yq '.audit[-1].new_reference' "$RECORD")"
  [ "$old_ref" = "https://ds.example.com/project/ds-123" ] || fail "audit old_reference wrong: $old_ref"
  [ "$new_ref" = "https://claude.ai/artifact/new-ds-789" ] || fail "audit new_reference wrong: $new_ref"

  # Audit entry has discovered_via
  local audit_dv
  audit_dv="$(yq '.audit[-1].discovered_via' "$RECORD")"
  [ "$audit_dv" = "rebind" ] || fail "audit discovered_via should be rebind, got: $audit_dv"

  # Audit entry has actor and timestamp
  local audit_actor audit_at
  audit_actor="$(yq '.audit[-1].actor' "$RECORD")"
  audit_at="$(yq '.audit[-1].at' "$RECORD")"
  [ "$audit_actor" = "test-rebind-actor" ] || fail "audit actor should be test-rebind-actor, got: $audit_actor"
  [[ "$audit_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || fail "audit timestamp should be ISO-8601, got: $audit_at"
}

@test "rebind: boolean --dry-run as last argument parses correctly" {
  assert_script_exists
  _seed_rebind_record "draft"

  # --dry-run as the very last argument (no trailing value)
  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --dry-run
  [ "$status" -eq 0 ] || fail "rebind with --dry-run as last arg should succeed: $output"
  [[ "$output" == *"new-ds-789"* ]] || fail "dry-run output missing"
}

@test "rebind: review state refused with diagnostic" {
  assert_script_exists
  _seed_rebind_record "review"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --execute
  [ "$status" -ne 0 ] || fail "rebind should be refused in review state"
  [[ "$output" == *"rebind refused: design record is in review state"* ]] || \
    fail "expected review-state diagnostic, got: $output"
}

@test "rebind: idempotent when already on artifact surface with same reference" {
  assert_script_exists
  _seed_rebind_record "draft" "https://claude.ai/artifact/new-ds-789"
  # Set surface to artifact already
  yq -i '.design_system_project.surface = "artifact"' "$RECORD"

  capture_record_state "$RECORD"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --execute
  [ "$status" -eq 0 ] || fail "idempotent rebind should succeed: $output"
  [[ "$output" == *"already on target surface"* ]] || \
    fail "should report already on target surface, got: $output"

  # No mutation
  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}

@test "rebind: --project product_design_project is refused" {
  assert_script_exists
  _seed_rebind_record "draft"

  run "$SCRIPT" rebind --project product_design_project --target "https://claude.ai/artifact/new-789" --execute
  [ "$status" -ne 0 ] || fail "rebind with --project product_design_project should be refused"
  [[ "$output" == *"--project must be design_system_project"* ]] || \
    fail "expected project-guard diagnostic, got: $output"
}

@test "rebind: --target equal to product_design_project reference is refused" {
  assert_script_exists
  _seed_rebind_record "draft"

  # The pd_ref is https://claude.ai/artifact/pd-456
  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/pd-456" --execute
  [ "$status" -ne 0 ] || fail "rebind targeting the pd reference should be refused"
  [[ "$output" == *"cross-wire the two project references"* ]] || \
    fail "expected cross-wire diagnostic, got: $output"
}

@test "rebind: null design_system_project is refused" {
  assert_script_exists
  # Seed a real v2 not-applicable record with design_system_project: null
  mkdir -p "$STATE_DIR"
  cat > "$RECORD" <<'EOF'
schema_version: "2.0"
applicability: not-applicable
design_state: draft
iteration: 1
project:
  reference: "not-applicable"
  discovered_via: "project-artifacts"
  questionnaire_record: "not-applicable"
design_system_project: null
product_design_project: null
reviews: []
approvals: []
overrides: []
audit: []
audit_head:
  count: 0
  last_digest: ""
EOF
  seed_roster_gaia

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-789" --execute
  [ "$status" -ne 0 ] || fail "rebind on null design_system_project should be refused"
  [[ "$output" == *"design_system_project is null"* ]] || \
    fail "expected null-ds diagnostic, got: $output"
}

@test "rebind: same reference from designsync flips surface to artifact" {
  assert_script_exists
  _seed_rebind_record "draft" "https://ds.example.com/project/ds-123"

  run "$SCRIPT" rebind --project design_system_project --target "https://ds.example.com/project/ds-123" --execute
  [ "$status" -eq 0 ] || fail "rebind same ref should succeed: $output"

  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "artifact" ] || fail "surface should flip to artifact, got: $surface"

  local state
  state="$(yq '.design_state' "$RECORD")"
  [ "$state" = "stale" ] || fail "state should be stale after rebind, got: $state"
}

@test "rebind: appears in valid-verbs error message" {
  assert_script_exists

  run "$SCRIPT" not-a-real-verb
  [ "$status" -ne 0 ] || fail "unknown verb should fail"
  [[ "$output" == *"rebind"* ]] || fail "valid-verbs error should list rebind, got: $output"
}

@test "rebind: in-lock review re-check blocks concurrent transition" {
  assert_script_exists

  # This is a structural test: the rebind function body must contain a review
  # state check inside the lock callback (_do_rebind) with the exact diagnostic.
  local body
  body="$(_extract_fn_body '_do_rebind' "$SCRIPT")"
  [[ "$body" == *"rebind refused"* ]] || fail "_do_rebind should contain the 'rebind refused' diagnostic for in-lock review re-check"
}

@test "rebind: neither --dry-run nor --execute is refused with diagnostic" {
  assert_script_exists
  _seed_rebind_record "draft"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789"
  [ "$status" -ne 0 ] || fail "rebind without --dry-run or --execute should be refused"
  [[ "$output" == *"rebind requires exactly one of --dry-run or --execute"* ]] || \
    fail "expected flag-required diagnostic, got: $output"
}

@test "rebind: both --dry-run and --execute is refused with diagnostic" {
  assert_script_exists
  _seed_rebind_record "draft"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --dry-run --execute
  [ "$status" -ne 0 ] || fail "rebind with both --dry-run and --execute should be refused"
  [[ "$output" == *"rebind requires exactly one of --dry-run or --execute"* ]] || \
    fail "expected flag-required diagnostic, got: $output"
}

@test "static: cmd_rebind enforces one-of dry-run/execute and delegates via locked mutate" {
  assert_script_exists

  local body
  body="$(_extract_fn_body cmd_rebind "$SCRIPT")"

  # Must enforce exactly-one-of --dry-run / --execute
  [[ "$body" == *'rebind requires exactly one of --dry-run or --execute'* ]] || \
    fail "cmd_rebind missing one-of --dry-run/--execute guard"

  # Must call _preflight_mutate before the lock
  grep -q '_preflight_mutate' <<<"$body" || \
    fail "cmd_rebind does not call _preflight_mutate"

  # Must delegate mutation through _locked_mutate _do_rebind
  grep -q '_locked_mutate _do_rebind' <<<"$body" || \
    fail "cmd_rebind does not delegate via _locked_mutate _do_rebind"
}

# =========================================================================
# --surface flag on init and reopen-applicable
# =========================================================================

@test "init: --surface artifact sets surface to artifact on ds project" {
  assert_script_exists
  seed_roster_gaia

  run "$SCRIPT" init --reference "https://ds.example.com/project/123" --discovered-via "project-artifacts" --surface artifact
  [ "$status" -eq 0 ] || fail "init with --surface artifact failed: $output"

  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "artifact" ] || fail "expected surface artifact, got: $surface"
}

@test "init: no --surface flag defaults to designsync" {
  assert_script_exists
  seed_roster_gaia

  run "$SCRIPT" init --reference "https://ds.example.com/project/123" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "init without --surface failed: $output"

  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "designsync" ] || fail "expected default surface designsync, got: $surface"
}

@test "reopen-applicable: --surface artifact sets surface on ds project" {
  assert_script_exists
  seed_roster_gaia

  # Create a not-applicable record first, then reopen with --surface artifact
  run "$SCRIPT" init-not-applicable
  [ "$status" -eq 0 ] || fail "init-not-applicable failed: $output"

  run "$SCRIPT" reopen-applicable --reference "https://ds.example.com/project/123" --discovered-via "project-artifacts" --surface artifact
  [ "$status" -eq 0 ] || fail "reopen-applicable with --surface artifact failed: $output"

  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "artifact" ] || fail "expected surface artifact, got: $surface"
}

@test "reopen-applicable: no --surface flag defaults to designsync" {
  assert_script_exists
  seed_roster_gaia

  run "$SCRIPT" init-not-applicable
  [ "$status" -eq 0 ] || fail "init-not-applicable failed: $output"

  run "$SCRIPT" reopen-applicable --reference "https://ds.example.com/project/123" --discovered-via "project-artifacts"
  [ "$status" -eq 0 ] || fail "reopen-applicable without --surface failed: $output"

  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "designsync" ] || fail "expected default surface designsync, got: $surface"
}


# =========================================================================
# rebind --discovered-via enum validation
# =========================================================================

@test "rebind: bogus --discovered-via value is refused without mutation" {
  assert_script_exists
  _seed_rebind_record "draft"

  capture_record_state "$RECORD"

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --discovered-via "bogus" --execute
  [ "$status" -ne 0 ] || fail "rebind with bogus discovered_via should be refused"
  [[ "$output" == *"bogus"* ]] || fail "diagnostic should name the bad value, got: $output"

  assert_record_unchanged "$RECORD" "$PRE_SHA" "$PRE_INODE" "$PRE_MTIME" "$PRE_SIZE"
}


# =========================================================================
# null-iteration: zero-padded octal values
# =========================================================================

@test "null-iteration: zero-padded 08 treated as base-10 on stale-to-review" {
  assert_script_exists
  seed_minimal_record "stale" 1
  seed_roster_gaia
  # Write zero-padded iteration that crashes bash octal arithmetic
  _V="08" yq -i '.iteration = strenv(_V)' "$RECORD"

  run "$SCRIPT" transition --to review --actor ci --force-iteration "design updated: zero-padded 08 test"
  [ "$status" -eq 0 ] || fail "zero-padded 08 stale-to-review should succeed: $output"

  local iter
  iter="$(yq '.iteration' "$RECORD")"
  [ "$iter" -eq 9 ] || fail "iteration should be 9 after 08->bump, got: $iter"
}


# =========================================================================
# rebind: v1.0 record is migrated then rebound successfully
# =========================================================================

@test "rebind: v1.0 record is migrated then rebound successfully" {
  assert_script_exists
  seed_minimal_record "draft" 1
  seed_roster_gaia

  run "$SCRIPT" rebind --project design_system_project --target "https://claude.ai/artifact/new-ds-789" --execute --actor "test-v1-rebind"
  [ "$status" -eq 0 ] || fail "rebind on v1.0 record should succeed after migration: $output"

  # Verify the record is now v2 with correct references
  local sv
  sv="$(yq '.schema_version' "$RECORD")"
  [ "$sv" = "2.0" ] || fail "schema_version should be 2.0 after migration, got: $sv"

  local ds_ref
  ds_ref="$(yq '.design_system_project.reference' "$RECORD")"
  [ "$ds_ref" = "https://claude.ai/artifact/new-ds-789" ] || fail "ds reference should be updated, got: $ds_ref"

  local surface
  surface="$(yq '.design_system_project.surface' "$RECORD")"
  [ "$surface" = "artifact" ] || fail "surface should be artifact, got: $surface"

  local state
  state="$(yq '.design_state' "$RECORD")"
  [ "$state" = "stale" ] || fail "state should be stale after rebind, got: $state"
}

# ===========================================================================
# integration_source fail-closed enum value
# ===========================================================================

@test "transition with integration-source fail-closed is accepted and persisted" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state missing --integration-source fail-closed
  [ "$status" -eq 0 ] || fail "transition with integration-source fail-closed should succeed but got: $output"

  local audit_source
  audit_source="$(yq '.audit[-1].integration_source' "$RECORD")"
  [ "$audit_source" = "fail-closed" ] || fail "audit integration_source should be fail-closed but is $audit_source"
}

@test "transition with integration-source fail-closed passes schema validation" {
  assert_script_exists
  # shellcheck source=/dev/null # the path is built from $SCRIPTS_DIR at run time and is not followed without -x
  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state missing --integration-source fail-closed
  [ "$status" -eq 0 ] || fail "transition should succeed but got: $output"

  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent — cannot proceed"
  [ "$status" -eq 0 ] || fail "schema validation failed after fail-closed transition: $output"
}

@test "existing attested and probed records still validate after fail-closed addition" {
  assert_script_exists
  # shellcheck source=/dev/null # the path is built from $SCRIPTS_DIR at run time and is not followed without -x
  source "$SCRIPTS_DIR/lib/validate-artifact-schema.sh"

  # Test attested
  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state available --integration-source attested
  [ "$status" -eq 0 ]
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent"
  [ "$status" -eq 0 ] || fail "attested record should validate: $output"

  # Test probed — rebuild record
  rm -f "$RECORD"
  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state missing --integration-source probed
  [ "$status" -eq 0 ]
  run validate_artifact_schema "$SCHEMA" "$RECORD"
  [ "$status" -ne 3 ] || fail "schema validation backend absent"
  [ "$status" -eq 0 ] || fail "probed record should validate: $output"
}

@test "invalid integration-source still refused with updated legal-values text" {
  assert_script_exists

  run "$SCRIPT" init --reference test --discovered-via "project-artifacts"
  [ "$status" -eq 0 ]
  run "$SCRIPT" transition --to review --actor ci
  [ "$status" -eq 0 ]

  run "$SCRIPT" transition --to stale --actor ci \
    --integration-state available --integration-source fabricated
  [ "$status" -ne 0 ] || fail "should refuse invalid integration-source"

  [[ "$output" == *"fabricated"* ]] || fail "diagnostic should name the invalid value"
  [[ "$output" == *"fail-closed"* ]] || fail "legal values list should include fail-closed"
}
