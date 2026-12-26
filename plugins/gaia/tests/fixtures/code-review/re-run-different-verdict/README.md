# Fixture: re-run-different-verdict

Covers a re-run in a later review round with a different verdict: round 1 gives PASSED, round 2 gives FAILED. The report of round 1 is kept. `gaia-code-review.bats` checks the rule in the skill text; `review-report-rounds.bats` runs the skill's path block for both rounds.

## Expected

- Round 1 writes `code-review-{key}.md` with verdict APPROVE.
- Round 2 writes `code-review-{key}-pass2.md` with verdict REQUEST_CHANGES, and `code-review-{key}.md` is unchanged.
- A re-run within round 2 replaces `code-review-{key}-pass2.md`.
- The Review Gate has one Code Review row: FAILED, pointing at the round 2 report.
