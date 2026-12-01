# Selective test runs: agent contract (draft v1)

Status: Draft. This file defines how agents (and people) call selective test runs and what they get back. Platform mechanics (the spc transform, the API field, delivering selections to jobs) are covered in the main proposal.

## 1. Design rules

1. **One call does the job.** In the CLI, no argument is required: the project, branch and commit come from git.
2. **Normalize, don't reject.** Accept the paths agents naturally have. Run whatever resolves, and report the rest with suggestions.
3. **Validate before scheduling.** Every problem that can be found before CI minutes are spent is found then, in seconds.
4. **Every error says how to fix it.** Each error has a stable code, one sentence on what is wrong, and the exact fix.
5. **Every response says what to do next.** `next` always holds the exact follow-up call.
6. **Tell "your code failed" from "your call was wrong" from "the platform failed".** Each has its own outcome and exit code.
7. **Never a false green.** `passed` means the selected tests actually ran.
8. **One contract, every surface.** The CLI and both MCP servers return the same shapes. The contract is versioned and changes are additive only.

## 2. Surfaces

| Operation | CLI | sem-ai plugin tool | Remote MCP tool |
|---|---|---|---|
| Run tests | `sem-ai test run` | `test_run` | `tests_run` |
| Get status/result | `sem-ai test status <run_id>` | `test_status` | `tests_status` |
| Discover targets | `sem-ai test targets` | `test_targets` | `tests_targets` |
| Set up a repo | `sem-ai test init` | none | none |

Names follow each surface's existing convention. sem-ai already has `test summary`/`test report` (`test_summary`, `test_report`); the remote MCP uses `<plural noun>_<verb>` (`workflows_run`, `tasks_run`).

## 3. `test run`

### 3.1 Input

```ts
interface RunInput {
  // What to run. See 3.2 for accepted forms.
  // Omitted or empty: run what the branch changed (3.3).
  tests?: string[];
  // Also include tests affected by the branch's changes (union with `tests`).
  // Defaults to true when `tests` is empty, false otherwise.
  changed?: boolean;
  // Extra non-test checks, by profile name from selective.yml, e.g. ["lint"].
  include?: string[];

  // Where. The CLI infers all of these from git.
  // The remote MCP needs `project` and `branch`.
  project?: string;      // project name, project UUID, or repository URL
  branch?: string;
  commit_sha?: string;   // CLI default: local HEAD. MCP default: branch head now (echoed back).

  // Behavior
  wait_seconds?: number; // default 100, max 600, 0 = return right after scheduling
  dry_run?: boolean;     // resolve and validate, return the plan, schedule nothing
  force_new?: boolean;   // skip idempotent reuse (3.5), e.g. to re-check a flaky test
  push?: boolean;        // CLI only: push HEAD to its upstream before running
}
```

The default wait is 100 seconds because Claude Code's Bash tool times out at 2 minutes by default, and MCP clients also cut off long calls. A run that outlives the wait returns `status: "running"`, and `next` holds the `test status` call.

CLI form:

```
sem-ai test run [TESTS...] [--changed] [--include PROFILE]... [--project P] [--branch B]
                [--commit SHA] [--wait SECONDS] [--dry-run] [--force-new] [--push] [--json]
```

### 3.2 Accepted test inputs and how they are resolved

The CLI resolves paths relative to the current directory first (agents often `cd` into a service), then relative to the repo root. Existence is checked against **the commit's tree**, not the working tree.

| Form | Example | Handling | Resolution |
|---|---|---|---|
| Repo-relative path | `plumber/ppl/test/ppl/foo_test.exs` | as is | `matched` |
| Absolute path in repo | `/home/me/semaphore/front/test/x_test.exs` | made repo-relative | `matched` |
| Service-relative path | `test/ppl/foo_test.exs` | tried against each target's `strip_prefix`. One hit: matched. Several: listed as candidates | `matched` / `ambiguous` |
| `path:line` | `front/test/x_test.exs:42` | kept if the target has `supports_line`, otherwise reduced to the path | `matched` / `downgraded` |
| Directory | `plumber/ppl/test/ppl/` | passed through if the target has `accepts_dirs`, otherwise expanded to the test files in the commit | `matched` / `expanded` |
| Glob | `front/test/**/*_live_test.exs` | expanded against the commit | `expanded` |
| Source file | `plumber/ppl/lib/ppl/foo.ex` | mapped through the target's `sources` rules; that target runs its whole job | `mapped_from_source` |
| Test name | `"creates a pipeline"` | Phase 3, via test history. Until then: unsupported, with a hint | `unsupported` |

Rules:
- Duplicates are removed. If one job gets both a whole-job input and specific files, the whole job wins.
- Inputs containing shell or make metacharacters (`$`, `` ` ``, `;`, `|`, `&`, quotes, newline) are rejected one by one (`rejected`). Test lists end up in env vars that tools like `make` expand.
- **The run goes ahead if at least one input resolves.** Every input appears in `inputs` with its resolution, and anything not run is listed in `warnings`. If nothing resolves: `NO_TESTS_MATCHED`.

```ts
interface InputResolution {
  input: string;
  resolution: "matched" | "expanded" | "downgraded" | "mapped_from_source"
            | "ambiguous" | "unmatched" | "not_in_commit" | "unsupported" | "rejected";
  resolved: string[];      // exactly what is passed to the test runner
  target?: string;         // target id
  note?: string;           // one sentence: what happened and why
  suggestions?: string[];  // closest valid inputs, for unmatched / ambiguous / not_in_commit
}
```

### 3.3 Changed mode

Used when `tests` is empty, or when `changed: true` is passed:
1. Diff the commit against `merge-base(commit, origin/<default branch>)`.
2. Changed test files that match a target run directly.
3. Changed source files map through `sources` to whole target jobs.
4. Phase 2: when there's no `selective.yml`, fall back to the pipeline's own `change_in` paths (spc already parses them), at block level.
5. If nothing maps: `NOTHING_TO_RUN`, with the changed files listed.

### 3.4 Size handling

If the resolved test list for a target is too big, that target runs its **whole job** instead, with the note `coarsened: list over budget`. This is never an error. Budgets:
- **Phase 1:** 32 KiB for the whole request. The largest targets are coarsened first.
- **Phase 2:** per-job files, with a 1 MB request cap. Only going over the request cap is an error (`SELECTION_TOO_LARGE`).

### 3.5 Idempotency and superseding

- **Key:** `sha256(project, commit_sha, normalized plan, include)`.
- **Reuse:** a call with the same key returns the existing run (`reused: true`) if that run is still going, or finished within 24 h as `passed`, `tests_failed` or `job_failed`. Runs that ended in `platform_error` or `canceled` are never reused. `force_new` skips reuse.
- **Phase 1:** reuse comes from a local cache in the CLI (`.git/sem-ai/test-runs.json`).
- **Phase 2:** reuse is server-side. The key is sent as the schedule `request_token`, which plumber already deduplicates on (`plumber/ppl/lib/ppl/actions/schedule_impl.ex`). This needs a small public API change: the API currently generates a random token (`public-api/v1alpha/lib/pipelines_api/workflow_client/wf_request_formatter.ex`).
- **Superseding:** a new run with a different key on the same branch cancels selective runs still in progress on that branch, and returns their ids in `superseded`. Phase 1 does this with `auto_cancel` in the transform (the demo project only has selective runs). Phase 2 uses a dedicated selective queue.

### 3.6 Checks before scheduling (in order)

**CLI:**
1. git repo
2. project resolved
3. authorized
4. no uncommitted changes in selected targets
5. HEAD pushed (or `--push`)
6. `selective.yml` valid at the commit
7. target blocks and jobs exist in the pipeline file at the commit
8. inputs resolved
9. size
10. idempotency lookup
11. schedule

**Remote MCP:** the same list, minus the local git checks, plus: the branch and commit exist in the repository.

On uncommitted changes:
- Under a selected target's paths, they cause `UNCOMMITTED_CHANGES`. The run would test code the agent isn't looking at.
- Anywhere else, they only produce a warning.

## 4. Result

`test run` and `test status` return the same shape.

```ts
interface RunResult {
  contract_version: "1";
  run_id: string;                    // workflow id
  url: string;
  status: "queued" | "running" | "done";
  outcome?: Outcome;                 // set when status is "done"
  reused?: boolean;
  superseded?: string[];
  commit: { project: string; branch: string; sha: string };
  plan: PlanTarget[];
  inputs: InputResolution[];
  counts?: {
    selected_files: number;          // test files passed to runners (0 for whole-job targets)
    executed_tests: number;          // test cases in the JUnit reports
    passed: number; failed: number; skipped: number;
  };
  failures?: TestFailure[];          // max 20 in detail; the rest only counted
  failed_jobs?: FailedJob[];
  timing: { queued_s?: number; elapsed_s: number; typical_full_run_s?: number };
  warnings: string[];
  next: NextStep[];                  // always present; first entry is the recommended step
}

type Outcome = "passed" | "tests_failed" | "job_failed" | "no_tests_ran" | "platform_error" | "canceled";

interface PlanTarget {
  target: string;                    // target id
  block: string; job: string;
  mode: "selected" | "whole_job";
  tests: string[];                   // empty in whole_job mode
  setup_blocks: string[];            // upstream blocks that also run
}

interface TestFailure {
  test: string;                      // suite + name
  file?: string; line?: number;      // from JUnit when the reporter includes them
  message: string;                   // assertion message, max 1 KB
  excerpt: string;                   // max 40 lines / 4 KB
  target: string; job_url: string;
}

interface FailedJob {
  block: string; job: string;
  failed_command?: string; exit_code?: number;
  platform_reason?: string;          // set only for platform failures
  excerpt: string;                   // tail of the failing command's output, max 40 lines
  job_url: string;
}

interface NextStep {
  why: string;
  cli?: string;                                  // exact command
  mcp?: { tool: string; args: Record<string, unknown> };
}
```

The whole result stays under about 16 KB so it fits comfortably in an agent's context. Details are cut off before counts are.

### 4.1 Outcomes

| Outcome | Meaning | Exit | `next` (first entry) |
|---|---|---|---|
| `passed` | All jobs passed **and** every `selected`-mode target ran at least one test | 0 | Selected tests passed; the full suite runs when the PR is marked ready for review |
| `tests_failed` | At least one test failed or errored in JUnit | 1 | Fix, commit, push, then rerun the same call (exact command given) |
| `job_failed` | A job failed with no test failures: compile error, failing setup, lint | 1 | Read the excerpt; the failing command is given; `sem-ai job log <id>` for the full log |
| `no_tests_ran` | Jobs passed but a `selected` target ran 0 tests (wrong path, env var not wired) | 1 | Check the paths, or run `sem-ai test targets` to see how the target receives tests |
| `platform_error` | The platform failed: agent lost, job stuck, quota, init job failed for a platform reason | 3 | Rerun the same call with `force_new` |
| `canceled` | Superseded by a newer run, or stopped by a person | 3 | If superseded: `test status` on the newer run |

When several apply, the first in this order wins: `tests_failed` > `job_failed` > `no_tests_ran` > `platform_error` > `passed`. All failed jobs are listed in either case.

If a target publishes no JUnit report, `passed` comes with the warning `unverified: <target> publishes no test report`.

How `platform_error` is detected:
- **Phase 1:** best effort, from the job's result reason.
- **Phase 2:** exact.

### 4.2 CLI exit codes

| Code | Meaning |
|---|---|
| 0 | `passed` |
| 1 | Your code or CI config failed: `tests_failed`, `job_failed`, `no_tests_ran` |
| 2 | Bad call; nothing was scheduled. Read `error.fix` |
| 3 | Not your code: `platform_error`, `canceled`, rate limit, API unavailable |
| 4 | Still running after `--wait`. Run the `test status` command from `next` |

### 4.3 CLI text output (default; `--json` prints `RunResult`)

The first line is always `STATUS  summary`, and the output ends with `Next:`.

```
FAILED  1 of 4 tests failed · Ppl: QA / Test · 2m10s (full run ≈ 24m)
Run 7b1c2e…  https://<org>.semaphoreci.com/workflows/7b1c2e…

✗ Ppl.FooTest "creates a pipeline"   test/ppl/foo_test.exs:42
    Assertion with == failed
    left:  "failed"
    right: "done"

Inputs:
  plumber/ppl/test/ppl/foo_test.exs   matched → ppl (Ppl: QA / Test)
  test/ppl/bar_test.exs               matched → ppl (resolved to plumber/ppl/test/ppl/bar_test.exs)
  plumber/ppl/test/ppl/baz_test.exs   not in commit 3f2a1c9 — commit and push it first

Next:
  Fix the failure, commit, push, then:
  sem-ai test run plumber/ppl/test/ppl/foo_test.exs test/ppl/bar_test.exs
```

```
RUNNING  Ppl: QA / Test · 1m40s elapsed · setup done, tests running
Run 7b1c2e…

Next:
  sem-ai test status 7b1c2e… --wait 100
```

## 5. `test status`

```ts
interface StatusInput { run_id: string; wait_seconds?: number /* default 100, max 600 */ }
```

Returns `RunResult`. Error: `RUN_NOT_FOUND`.

## 6. `test targets`

Lets an agent see what it can run. The same data is used to build `suggestions`.

```ts
interface TargetsInput { project?: string; branch?: string; commit_sha?: string }

interface TargetsResult {
  contract_version: "1";
  config_source: "selective.yml" | "change_in" | "none";
  targets: {
    id: string; block: string; job: string;
    match: string[]; sources: string[];
    supports_line: boolean; accepts_dirs: boolean;
    example: string;                 // e.g. "sem-ai test run plumber/ppl/test/ppl/foo_test.exs"
  }[];
  profiles: { name: string; jobs: string[] }[];
  next: NextStep[];
}
```

## 7. Errors

An error means nothing was scheduled, apart from the transient errors marked below.

```ts
interface ErrorResult {
  contract_version: "1";
  error: {
    code: string;                    // stable, SCREAMING_SNAKE_CASE
    message: string;                 // one sentence: what is wrong
    fix: string;                     // the exact action to take
    retry: "after_fix" | "same_call" | "no";
    details?: Record<string, unknown>;
    alternatives?: NextStep[];
  };
}
```

Example:

```json
{
  "contract_version": "1",
  "error": {
    "code": "HEAD_NOT_PUSHED",
    "message": "Commit 3f2a1c9 is not on origin/feature-x, and CI can only test pushed commits.",
    "fix": "git push origin feature-x, then rerun the same command (or add --push).",
    "retry": "after_fix",
    "alternatives": [{ "why": "To test uncommitted changes instead", "cli": "sem-ai testbox run …" }]
  }
}
```

| Code | When | Fix | Retry | Phase |
|---|---|---|---|---|
| `NOT_IN_GIT_REPO` | CLI run outside a git repo | `cd` into the repo, or pass `--project` and `--branch` | after_fix | 1 |
| `PROJECT_NOT_FOUND` | No project uses this repo's remote | Pass `--project`; projects you can access are listed | after_fix | 1 |
| `PROJECT_AMBIGUOUS` | Several projects use this repo (e.g. a fork and the original) | Pass `--project`; candidates are listed | after_fix | 1 |
| `ORG_AMBIGUOUS` | Remote MCP: project name exists in several of your orgs | Pass the project UUID | after_fix | 2 |
| `NOT_AUTHORIZED` | Missing a permission on the project | Ask a project admin for a role that has `<permission>` | no | 1 |
| `FEATURE_DISABLED` | Selective runs are turned off for the org or project | Ask an org admin to enable them | no | 2 |
| `UNCOMMITTED_CHANGES` | Uncommitted changes under a selected target's paths | Commit and push, or use `sem-ai testbox run` for uncommitted code | after_fix | 1 |
| `HEAD_NOT_PUSHED` | Local HEAD isn't on the remote branch | `git push origin <branch>`, or add `--push` | after_fix | 1 |
| `BRANCH_NOT_FOUND` / `COMMIT_NOT_FOUND` | Remote MCP: not in the repository | Push first; check the name or SHA | after_fix | 2 |
| `NO_CONFIG` | No `selective.yml` and no fallback possible | `sem-ai test init`; alternative: run the full workflow | after_fix | 1 |
| `CONFIG_INVALID` | `selective.yml` fails validation | Fix the file at `<line>`: `<problem>` | after_fix | 1 |
| `TARGET_NOT_IN_PIPELINE` | `selective.yml` names a block or job that isn't in the pipeline at this commit | Update `selective.yml`; the closest names are listed | after_fix | 1 |
| `NO_TESTS_MATCHED` | No input resolved | Per-input `suggestions`; `sem-ai test targets` | after_fix | 1 |
| `NOTHING_TO_RUN` | Changed mode found nothing that maps to a target | Pass tests explicitly; the changed files are listed | after_fix | 1 |
| `SELECTION_TOO_LARGE` | Over the request cap even after coarsening | Narrow the selection | after_fix | 2 |
| `RATE_LIMITED` | Too many runs | Wait `retry_after_s`, then the same call | same_call | 1 |
| `PLATFORM_UNAVAILABLE` | API error or timeout | Retry the same call | same_call | 1 |
| `RUN_NOT_FOUND` | Unknown `run_id` given to `test status` | Use the `run_id` returned by `test run` | after_fix | 1 |
| `BRANCH_NOT_DETECTED` | Detached HEAD, and not exactly one remote branch contains the commit (with exactly one, it's used, with a warning) | Pass `--branch` | after_fix | 1 |
| `REQUEST_REJECTED` | The API rejected the request with a 4xx other than 401/403/404/429 | Read the API message in `details` | after_fix | 1 |

`RATE_LIMITED` and `PLATFORM_UNAVAILABLE` exit with 3; all the others exit with 2.

## 8. Tool descriptions (draft text, used as written)

### `tests_run` / `test_run`

```
Run specific tests in Semaphore CI against a pushed commit and get the failures back.

Runs only the CI jobs needed for the tests you pass, plus their setup blocks (image builds,
services), in the project's real CI environment. Usually much faster and cheaper than a full
workflow.

Use it when:
- the tests need services or setup that aren't available locally (databases, Docker images,
  other services), or you want CI's verdict on a few tests before marking a PR ready.
Don't use it when:
- the test runs locally in seconds: run it locally.
- your changes aren't committed and pushed: push first, or use testbox_run for uncommitted code.
- you need the full suite: it runs when the PR is marked ready for review.

tests: test files, directories, globs or file:line. Paths may be repo-relative or relative to a
service directory. Source files are accepted and mapped to the tests that cover them. Omit
tests to run what the branch changed.

Returns outcome (passed, tests_failed, job_failed, no_tests_ran, platform_error, canceled), the
failing tests with file, line and message, and `next` with the exact follow-up call. If the run
is still going after wait_seconds, call tests_status with run_id.
```

### `tests_status` / `test_status`

```
Get the status or final result of a test run started with tests_run. Waits up to wait_seconds
for it to finish. Returns the same result shape as tests_run.
```

### `tests_targets` / `test_targets`

```
List what tests_run can run in this project: test targets (which paths they accept, which CI
job runs them) and optional check profiles such as lint. Use it when tests_run reports
unmatched paths, or to find the right path format.
```

### Snippet that `sem-ai test init` adds to AGENTS.md / CLAUDE.md

```md
## Running tests in CI
- To check specific tests in CI: commit, push, then `sem-ai test run <test files>`.
  It runs only those tests (plus required setup) and prints failures with file:line.
  With no arguments it runs the tests affected by this branch's changes.
- Exit codes: 0 passed · 1 your code failed (read the output) · 2 bad call (read `fix`)
  · 3 platform issue (retry) · 4 still running (run the `sem-ai test status` command it prints).
- Fast unit tests that run locally in seconds: run them locally instead.
- The full suite runs when the PR is marked ready for review.
```

## 9. Repo config: `.semaphore/selective.yml`

This is the contract for repo owners. Target `id`s are the names agents see.

```yaml
version: v1
pipeline_file: .semaphore/semaphore.yml     # default
targets:
  - id: ppl
    block: "Ppl: QA"
    job: "Test"
    match: ["plumber/ppl/test/**/*_test.exs"]
    exclude: []
    sources: ["plumber/ppl/lib/**"]          # source changes → this target, whole job
    strip_prefix: "plumber/ppl/"              # the job runs from this directory
    env: TEST_FILE                            # env var the job reads the list from
    format: space                             # space | newline | comma | regex
    supports_line: true
    accepts_dirs: true
    with_jobs: ["Credo"]                      # sibling jobs that always come along
    parallelism: 1                            # default: parallelism removed
  - id: front
    block: "Front: QA"
    job: "Elixir Tests"
    match: ["front/test/**/*_test.exs"]
    exclude: ["front/test/browser/**"]
    sources: ["front/lib/**"]
    strip_prefix: "front/"
    env: TEST_FILE
    supports_line: true
    accepts_dirs: true
profiles:
  lint: ["*: QA/Credo", "*: QA/Lint"]
  checks: ["*: Deployment Preconditions/Check code"]
```

`sem-ai test init` writes a first version. It reads the pipeline, proposes targets for jobs that look like test jobs, and adds the AGENTS.md snippet.

## 10. What ships in which phase

| Element | Phase 1 (CLI, demo project) | Phase 2 (native) | Phase 3 |
|---|---|---|---|
| `test run` / `status` / `targets` / `init` in the CLI | yes | | |
| sem-ai plugin tools and remote MCP tools | plugin tools wrap the CLI | remote MCP, same contract | |
| Paths, globs, dirs, `path:line`, service-relative, source mapping | yes (CLI resolves) | resolved in spc | |
| Changed mode | from the local git diff | server-side; `change_in` fallback | |
| Test-name inputs | | | from test history |
| Idempotency | local cache | `request_token` passed through to plumber | |
| Superseding | `auto_cancel` set by the transform | dedicated queue | |
| `no_tests_ran` check | from test-results | | |
| `platform_error` detection | best effort | exact | |
| `typical_full_run_s` | | from insights | |
| `FEATURE_DISABLED`, `ORG_AMBIGUOUS` | | yes | |

## 11. How we know it works

Agent evals on the demo fork, using `claude plugin eval` for the sem-ai plugin. Tasks are realistic and don't mention the tool: "fix this failing plumber test", "add a field to X in front", "a teammate says Y is broken". Metrics:

| Metric | What it tells us | Initial target |
|---|---|---|
| Tool chosen without prompting, on tasks where local runs can't work | discoverability, description quality | ≥ 70% |
| First-call success (scheduled without error) | input forgiveness | ≥ 80% |
| Recovery within one retry after an error | quality of `fix` and `next` | ≥ 95% |
| False greens (`passed` while the selected tests didn't run) | correctness | 0 |
| Selection misses (the ready-for-review full run fails on tests not in the last selection) | whether the speedup is safe | tracked |
| Time to a passing run vs a full run | the value | tracked |

In production, count error codes and outcomes per surface. The most frequent `error.code` is the next thing to make more forgiving.

## 12. Open questions

- Is a 24 h reuse window for `passed` results right, or should reuse stop when the default branch moves?
- MCP progress notifications instead of (or as well as) `wait_seconds` polling?
- Should the CLI print JSON by default when stdout isn't a TTY? (Current choice: text unless `--json`.)
- Is `--push` worth having, or is it better for the agent to push explicitly?
- ~~MCP wait strategy~~ Resolved in Phase 1 (Appendix B, item 1): over MCP, `test_run` returns once the run is scheduled, and `test_status` waits at most 30 s per call.

## Appendix A. Phase 1 wire format: `SEM_SELECTION` v1

**Producer:** `sem-ai test run`. **Consumer:** `spc selective apply`, called from the project pre-flight check after `spc compile`.
**Transport:** the workflow API parameter `SEM_SELECTION`, as one compact JSON string of at most 32 KiB.
**Principle:** the client resolves everything (paths, profiles, `strip_prefix`). The transform only applies what it is given and checks it.

```ts
interface SelectionV1 {
  v: 1;
  pipeline_file?: string;        // basename this selection applies to; default "semaphore.yml"
  label?: string;                // pipeline name suffix " [<label>]"; default "selective"
  targets: SelectionTarget[];    // may be empty only if `include` is not
  include?: IncludeRule[];       // extra blocks/jobs, profiles already expanded by the client
}

interface SelectionTarget {
  block: string;                 // exact block name
  job: string;                   // exact job name in that block
  mode: "selected" | "whole_job";
  tests?: string[];              // mode "selected": non-empty, already relative to how the job runs
  env?: string;                  // mode "selected": env var the job reads
  format?: "space" | "newline" | "comma" | "regex";   // default "space"
  parallelism?: number;          // absent: remove `parallelism`; n >= 1: set it
  with_jobs?: string[];          // exact names of sibling jobs to keep in the same block
}

interface IncludeRule {
  block: string;                 // glob: `*` any run of characters, `?` one character, full-name, case-sensitive
  job?: string;                  // glob; absent = the whole block
}
```

Example:

```json
{"v":1,"targets":[{"block":"Ppl: QA","job":"Test","mode":"selected","tests":["test/ppl/foo_test.exs"],"env":"TEST_FILE","with_jobs":["Credo"]}],"include":[{"block":"*: QA","job":"Lint"}]}
```

### Transform rules (normative)

1. **Validate first.** Fail with a message naming the problem, and leave the output untouched, if any of these hold:
   - `v` is not 1
   - a target block or job is missing or not unique
   - the same block and job appear in more than one target
   - a `with_jobs` entry is missing
   - an include rule matches nothing
   - a target with mode `selected` has no `tests` or no `env`
   - `env` is not a valid identifier
   - `format` has an unknown value
   - `parallelism` is below 1, or is set on a job that uses `matrix`
   - a test entry is empty, or contains `$`, `` ` ``, `;`, `|`, `&`, `'`, `"`, `\`, or any control character

   Unknown fields are ignored with a warning, since the contract only ever adds fields. `whole_job` targets ignore `tests`, `env` and `format`.
2. **Target blocks** `T` = the blocks named in `targets`. **Included blocks** `I` = blocks matched by `include`. **Selected blocks** `S` = `T` plus `I`.
3. **Kept blocks** `K` = `S` plus every ancestor of `S`. Ancestors follow `dependencies`. If the pipeline declares no dependencies anywhere, blocks run in sequence, so every earlier block is an ancestor.
4. **Run conditions:**
   - Target blocks (`T`): remove `run`, `skip` and `filters`, so they always run.
   - A target block that the compiled conditions would have skipped: also remove `run`, `skip` and `filters` from all its ancestors. "Would have skipped" means only the exact reduced values: `run.when` is `"false"`, or `skip.when` is `"true"`. spc reduces a condition to a literal only when it contains nothing but `change_in`, so any other condition is left alone, and the summary prints a warning.
   - **Included blocks** (`I`, excluding `T`): keep their compiled conditions. A profile like `lint` runs only where a full run would have run it, and never forces other services' setup blocks.
   - Other kept blocks: unchanged.
   - Blocks not in `K`: remove `skip` and `filters`, and set `run: {when: "false"}`. They show as skipped, and skipped counts as passed for dependents.
5. **Jobs:**
   - Blocks in `S`: keep only target jobs, `with_jobs`, and jobs matched by include rules for that block. An include rule without `job` keeps all of the block's jobs.
   - Ancestors that aren't in `S`: unchanged.
   - Several targets in one block: union.
6. **Test list (mode `selected`):** add a job-level env var `{name: env, value: ...}`, replacing a job-level var of the same name. The value depends on `format`:
   - `space`: entries joined with `" "`
   - `newline`: entries joined with `"\n"`
   - `comma`: entries joined with `","`
   - `regex`: `^(` + regexp-quoted entries joined with `|` + `)$`
7. **Parallelism:** remove `parallelism` from target jobs, unless the target sets `parallelism`. `matrix` is left unchanged in Phase 1.
8. **Pipeline:**
   - remove `promotions`
   - `name` becomes `<name> [<label>]`
   - `auto_cancel` becomes `{running: {when: "true"}}`
   - `after_pipeline` and `queue` unchanged
9. **Output** is accepted by plumber's pipeline validation. spc's own `schemas/v1.0.yml` is out of date: it caps blocks at 100 and doesn't allow `after_pipeline` or `deployment_target`, so it can't be the yardstick for large pipelines. The same input always gives the same output.
10. **Summary.** Print a short summary to stdout for the init job log: kept blocks, the number of skipped blocks, the env vars injected per job, and any warnings.

CLI: `spc selective apply --input FILE --output FILE [--selection JSON | --selection-env NAME] [--pipeline-file PATH]`. The selection is read from the `SEM_SELECTION` env var by default. If `--pipeline-file`'s base name doesn't match the selection's `pipeline_file`, the input is copied unchanged. Exit code 0 on success, 1 on any error.

Note for repo owners: a `regex` value ends in `)$`. A job that reads it through `make` (`$(VAR)`) loses the `$`, because make expands `$)` to nothing. Read it from the shell, or escape it as `$$` in the Makefile.

## Appendix B. Phase 1 decisions made while building sem-ai

These extend or refine the sections above. Unless marked otherwise, they're now part of the contract.

1. **Waiting.**
   - CLI: `test run` and `test status` wait 100 s (max 600).
   - MCP: `test_run` returns as soon as the run is scheduled. `test_status` waits 30 s by default, is capped at 30 s, and warns when capped.

   Reason: every sem-ai MCP call holds one server-wide lock, so a long wait would stall every other sem-ai tool.
2. **MCP parameter names.**
   - `args`: a positional string, split on whitespace and commas.
   - `tests`: an array. On the CLI, `--test` works too.
   - Also `include`, `wait`, `dry-run`, `force-new`, and `run-id` (for `test_status`).
3. **Dry run.**
   - Returns `status: "dry_run"` with exit code 0, plus a `dry_run` object: request body, endpoint, selection size, idempotency key, `would_reuse`, `would_push`.
   - Validation errors still fail it, except project resolution: an unresolved project shows a warning and `project_id: "UNRESOLVED"`.
4. **Error mapping.**
   - The new codes are in §7.
   - Missing credentials → `NOT_AUTHORIZED`, with the fix `sem-ai connect`.
   - API 403 or 404 when creating the run → `NOT_AUTHORIZED`.
   - `--commit` with a SHA that isn't local → `COMMIT_NOT_FOUND`.
5. **Check order.** Errors are reported in the §3.6 order. Only **selected** targets are checked against the pipeline. An out-of-date entry for an unrelated target doesn't block the run; `test targets` warns about it instead.
6. **What counts as a target's paths** for `UNCOMMITTED_CHANGES`:
   - files matching the target's `match` or `sources`
   - if the target has no `sources`, everything under `strip_prefix`
   - untracked files count too
   - uncommitted edits to `selective.yml` or the pipeline file only produce a warning ("the run uses the version in commit X")
7. **More input forms.**
   - One pair of surrounding quotes is removed.
   - A list in one argument is split.
   - A bare word that isn't a path → `unsupported`, with a hint.
   - **A target id (`sem-ai test run ppl`) runs that target's whole job.**
   - `file:line:col` keeps the line.
8. **Profiles.**
   - Entries are written `"Block/Job"`, split on `" / "` when present, otherwise on the first `/`. There's a `{block, job}` form for names that contain `/`.
   - An unknown profile name gives a warning with a "did you mean" suggestion.
   - An include rule that matches nothing in the pipeline is dropped with a warning, because spc would reject the whole selection.
9. **Outcome details.**
   - A pipeline rejected at initialization (including a selection the transform refused) → `job_failed`, with a synthetic "Pipeline initialization" job.
   - A timeout → `job_failed`.
   - A job that never started → `platform_error`.
   - A pipeline that didn't pass and nothing explains why → `platform_error`, with a warning. It is never reported as passed.
10. **`superseded` is empty in Phase 1.** Canceling happens on the server, so listing ids would be guesswork. For a canceled run, `next` points to a newer cached run on the same branch.
11. **Reuse cache.**
    - Stored in `<git common dir>/sem-ai/test-runs.json`, shared across worktrees.
    - Keeps 7 days or 200 runs; reuse applies within 24 h.
    - Also stores the plan and inputs, so `test status` can show them.
12. **Added fields:** `PlanTarget.note`, `TargetInfo.strip_prefix/env/format`, `ProfileInfo.patterns/job_count`, `TargetsResult.config_path/warnings`. Also `--config FILE`, which reads a local draft `selective.yml`.
13. **Output format.** Text by default; JSON with `--json`. sem-ai's other commands default to JSON, but these follow the contract.

**Open (not yet adopted).** When no project matches the remote's owner/repo, project resolution falls back to matching the repo name alone. From an upstream clone, that can pick the fork's project. Proposal: treat a name-only match as `PROJECT_AMBIGUOUS` (or at least warn) unless `--project` is given.
