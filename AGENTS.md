# Agent notes

## Running tests in CI
- To check specific tests in CI: commit, push, then `sem-ai test run <test files>`.
  It runs only those tests (plus required setup) and prints failures with file:line.
  With no arguments it runs the tests affected by this branch's changes.
- Exit codes: 0 passed · 1 your code failed (read the output) · 2 bad call (read `fix`)
  · 3 platform issue (retry) · 4 still running (run the `sem-ai test status` command it prints).
- `sem-ai test targets` lists which test paths can be run this way.
- Fast unit tests that run locally in seconds: run them locally instead.
- The full suite runs when the PR is marked ready for review.
