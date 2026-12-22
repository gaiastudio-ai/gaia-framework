# Robot Framework

Robot Framework is a keyword-driven framework for acceptance tests and
acceptance-test-driven development. Tests are written as readable keyword
tables in `.robot` files; libraries (SeleniumLibrary, Browser, RequestsLibrary,
AppiumLibrary, SSHLibrary, DatabaseLibrary and others) supply the keywords.

## When to choose it

- Acceptance tests that product owners or testers read and write, phrased in
  business keywords rather than code.
- One suite style across web UI, REST APIs, mobile apps, SSH/CLI and databases.
- Teams that already maintain Robot suites or a shared keyword library.

Prefer a code-first runner (Playwright, Cypress, pytest) when the developers
own all end-to-end tests and readable keyword tables add no value.

## Place in the test strategy

- Test level: acceptance / end-to-end, at the top of the test pyramid. Keep
  the suite focused on critical user journeys; push rules and edge cases down
  to unit and integration tests.
- Quality gate: smoke-tagged suites before merge (`--include smoke` in an
  argument file), the full acceptance suite after merge or against a deployed
  environment.
- Traceability: tag each test with the requirement it verifies
  (`[Tags]    req-login`) so coverage can be reported per requirement.

## Adapter

The `robot-framework` adapter (category `e2e-runner`, provider `robot`) runs
the `.robot` files it is given. When it is given none (as with `/gaia-test-e2e`,
which runs the whole project suite), it runs the suites named in the argument
file, else `tests/acceptance/` or `tests/robot/`. Finding no suites is reported
as an error, not a pass:

```
robot --outputdir <private dir> --output output.xml --report NONE --log NONE \
      [--argumentfile <config>] [--variable BASE_URL:<target-url>] <suites...>
```

- `--config <file>` is passed as a Robot argument file (tags, variables,
  listeners, `--pythonpath`). Listeners and library paths are executable
  project code. The argument file may not set output locations (`--outputdir`,
  `--output`, `--log`, `--report`, `--xunit`, `--debugfile`, their short forms
  or abbreviations) or chain another argument file: the adapter owns its
  private output directory and rejects such a file.
- The run is bounded by `--timeout` (default from `adapter.json`), stopped
  with SIGTERM and then SIGKILL to its process group. A timed-out run is an
  error even if it wrote results. Without `timeout`, `gtimeout` or `perl` the
  adapter refuses to run. Only the `subprocess` runtime profile is supported.
- Outcomes: all tests run and passing is `passed`; failed tests, or a run in
  which every test was skipped, is `failed` with blocking findings (exit 0).
  A crash, interruption, data or option error, timeout, missing or invalid
  `output.xml`, output with no tests, or an exit code that does not match the
  failures in `output.xml` is `errored` (exit 1), which blocks the e2e verdict.
- Environment: Robot inherits the caller's environment, including any
  credentials in it, and suites, libraries and listeners can use the network.
  The adapter does not isolate credentials or network access.
- `--target-url <url>` becomes the Robot variable `${BASE_URL}`; suites should
  read the application URL from it.
- `output.xml` is read for pass, fail and skip counts. Each failed test is a
  blocking finding carrying the suite file, the test's line and the failure
  message.

Select it for `/gaia-test-e2e` with `test_execution.e2e.adapter: robot-framework`
in project-config.yaml or `--adapter robot-framework`. Check that it is
installed with `/gaia-list-tools`.

## Scaffolding

- Install: `pip install robotframework` plus the libraries the suites use
  (for example `robotframework-browser` or `robotframework-requests`); pin them
  in `requirements-test.txt` or the project's dependency file.
- Layout: `tests/acceptance/` (or `tests/robot/`) for suites,
  `tests/acceptance/resources/` for shared keyword files, and an argument file
  such as `tests/acceptance/robot.args`.
- Smoke wiring: one suite with one passing test, for example a test that opens
  `${BASE_URL}` and checks the page title.

## Project adapters

A tool the plugin does not ship can be added without a plugin release: put an
adapter (`adapter.json` and `run.sh`, following the shipped adapters) under
`.gaia/custom/adapters/<name>/`. A project adapter with the same name as a
shipped one replaces it, `/gaia-list-tools` marks it `[custom]`, and the test
strategy's tool inventory lists it.
