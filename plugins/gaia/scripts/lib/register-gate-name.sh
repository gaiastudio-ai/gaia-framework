#!/usr/bin/env bash
# register-gate-name.sh — Review Gate row name to findings-register gate name.
#
# The Review Gate table of a story and its findings register name the same six
# gates differently ("Test Automation" vs test-automate). This is the one
# mapping between them. Sourceable; no side effects.
#
# Do not use it for the review_gate.scope_globs config keys: those are derived
# from the row name ("Test Automation" is test-automation there).

# register_gate_name <row name>
# Prints the register gate name. Returns 1 and prints nothing for any other
# name, so a caller can never mistake an unknown gate for one without findings.
register_gate_name() {
  case "${1:-}" in
    "Code Review")        printf 'code-review\n' ;;
    "QA Tests")           printf 'qa-tests\n' ;;
    "Security Review")    printf 'security-review\n' ;;
    "Test Automation")    printf 'test-automate\n' ;;
    "Test Review")        printf 'test-review\n' ;;
    "Performance Review") printf 'performance-review\n' ;;
    *) return 1 ;;
  esac
}
