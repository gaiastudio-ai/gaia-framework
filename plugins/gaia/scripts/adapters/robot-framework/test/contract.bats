#!/usr/bin/env bats
# adapters/robot-framework/test/contract.bats — adapter contract parity.
# Exercises all four probe states: available, expected_and_missing,
# ran_and_errored, not_applicable. Run-time behaviour is covered by
# tests/robot-framework-adapter.bats.

load '../../_contract-helper.bash'
bats_require_minimum_version 1.5.0

setup() { contract_setup; }
teardown() { contract_teardown; }

@test "robot-framework contract: adapter.json + run.sh present and well-formed" {
  assert_files_exist
}

@test "robot-framework contract: state=available when tool on PATH and matching files" {
  assert_state "$(_contract_provider)" available "" 0 "" 0
  assert_fragment_shape
}

@test "robot-framework contract: state=expected_and_missing when tool absent from PATH" {
  assert_state "$(_contract_provider)" expected_and_missing "" 0 "" 0
  assert_fragment_shape
}

@test "robot-framework contract: state=ran_and_errored when run.sh exits non-zero" {
  assert_state "$(_contract_provider)" ran_and_errored "" 1 "robot crash" 0
  assert_fragment_shape
}

@test "robot-framework contract: state=not_applicable when the file-list is empty" {
  assert_state "$(_contract_provider)" not_applicable "EMPTY_FILE_LIST" 0 "" 0
  assert_fragment_shape
}
