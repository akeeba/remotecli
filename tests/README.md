# Akeeba Remote CLI test suites

Two layers, deliberately kept apart.

**Unit tests** run in-process, touch no network and no Docker, and cover the parts of the application which can
honestly be tested in isolation: command line parsing, the configuration file, option handling, and the credential and
host normalisation logic every command inherits from `AbstractCommand`.

**Integration tests** run Remote CLI as a program. It runs in a throwaway container, under a PHP version chosen by the
matrix, and talks over real HTTP to a throwaway web server which speaks all three versions of the Akeeba Backup JSON
API. Nothing is loaded in-process; the suite watches the tool the way a shell does — arguments in, exit code and output
out.

Neither suite ships. The PHAR is built from the `remotecli/` directory alone, so everything here is outside it by
construction, and `.gitattributes` keeps it out of `git archive` exports as well.

## Requirements

* **PHPUnit, installed globally.** It is deliberately *not* a dependency of this project: the PHAR we ship must not
  carry a test framework inside it. Both suites run it on the host — the remote E2E host, for a remote run.

  ```bash
  composer global require phpunit/phpunit
  export PATH="$PATH:$(composer global config bin-dir --absolute)"
  ```

* **Docker**, for the integration suite.
* **`akeeba/buildfiles`** checked out next to this repository (`../buildfiles`). The stack runs its shared
  `akeeba-e2e/php-apache` images, and `run.sh` uses its `remote.sh` to run on a remote E2E host.

`run.sh` installs the Composer dependencies itself when `remotecli/vendor` is missing.

## Running the suites

```bash
composer test          # or: phing test, or: tests/integration/docker/run.sh
```

All three are the same thing: `tests/integration/docker/run.sh` with no options. It runs the unit suite, then scrubs any previous
stack, brings a new one up, runs the integration suite from the host against it, and tears the stack down again. A run
which fails or is interrupted never leaves a stack behind. A suite which runs no tests or no assertions, or skips every
test, fails the run.

`run.sh` is the only supported entry point for the integration suite. Do not compose the stack or invoke
`phpunit -c phpunit-integration.xml` by hand: the suite needs `tests/config.php`, which `run.sh` generates, and a stack
whose state has been scrubbed. The unit suite alone is also just `phpunit`, which reads `phpunit.xml` and finishes in
well under a second.

| Option               | What it does                                                                               |
|----------------------|--------------------------------------------------------------------------------------------|
| `--php <version>`    | Run Remote CLI under this PHP version instead of the default.                              |
| `--matrix`           | Run the integration suite once under every PHP version in `E2E_PHP_MATRIX`.                |
| `--parallel N` | With `--matrix`, run up to N entries at the same time, each in a slot of its own. Needs a remote host |
| `--suite <name>`     | `unit`, `integration` or `all` (the default).                                              |
| `--filter <pattern>` | Passed straight through to PHPUnit.                                                        |
| `--skip-build`       | Do not ask `images.sh` to check the shared images; use them as they are.                   |
| `--keep-containers`  | Leave the stack up afterwards, and reuse it if it is already up with the same PHP versions. |
| `--no-tests`         | Bring the stack up and leave it up, but do not run anything.                               |
| `--down`             | Tear the stack down and exit.                                                              |
| `--host <dest>`      | Run on this E2E host (an SSH destination), or `local`.                                     |
| `--slot <n>`         | On a remote host, use (or with `--down`, take down) this slot.                             |

The fast iteration loop is `--keep-containers --skip-build`: re-running against a stack which is already up takes a
couple of seconds. Nothing is baked into an image — the fixture, its vhost and its `php.ini` are mounted read-only, and
the working copy is mounted into the CLI container — so an edit takes effect on the next request either way.

Settings live in `tests/integration/docker/.env`, copied from `env.dist` on the first run.

### The stack

Both containers run the shared `akeeba-e2e/php-apache:<php>` image from `../buildfiles/docker/e2e/`. `run.sh` asks
`images.sh ensure` for the fixture's PHP version and for each CLI PHP version before Compose starts; an image is built
only when it is missing or its inputs changed. A PHP version must be listed in `../buildfiles/docker/e2e/versions`
before `env.dist` can use it.

* `web` is the fixture, on `E2E_SERVER_PHP_VERSION`. Its state lives on a tmpfs, so nothing outlives the container,
  and its health check answers only once that state has been written.
* `cli` is where Remote CLI runs, on `E2E_PHP_VERSION`. It is the same image, started as `sleep infinity`; the suite
  runs Remote CLI in it with `docker compose exec`. Its `$HOME` is a tmpfs, so the configuration file tests never touch
  the one on the host.

`remote.php` needs `remotecli/arccli_version.php`, which only the PHAR build writes. When it is missing, `run.sh`
writes one from `build/templates/arccli_version.php` with the version `0.0.0-e2e`, and removes it again with the
stack. A version file the build wrote is never touched.

No container, network or project has a fixed name, and every container and the network carry the label
`org.akeeba.e2e=1`, as does the one-off container `PhpVersionGuardTest` starts.

### Test run records

Every run leaves one JSON file per suite and PHP version in `tests/integration/reports/`: the commit, whether there were
uncommitted changes, the versions, and each test's outcome. Runs on a remote host bring theirs back there. A suite which
could not start is recorded as `incomplete`. A raw `phpunit` records nothing. The folder is ignored by Git, and the records
are never pruned, unlike the JUnit report and the log next to them, which the next run replaces. Details: "Test run
records" in `../buildfiles/README.md`.

### Remote E2E hosts

`--host`, `E2E_DOCKER_HOST` in `.env`, or `e2e.docker.host` in the Phing properties files sends the whole run to
another machine over SSH; see "Remote E2E hosts" in `../buildfiles/README.md`. Each remote run gets a slot of its own —
a staging tree, a Compose project and a published port — so any number can run at once. The whole matrix is one run
in one slot, its legs one after the other, unless `--parallel=N` says otherwise: then up to N entries run at the same
time, each in a slot of its own. The JUnit reports and PHPUnit logs from `tests/integration/reports/` are brought back into
`tests/integration/remote-results/`.

### A hung `docker compose exec`

`docker compose exec` has been seen to never return ([issue 12](https://github.com/akeeba/remotecli/issues/12)). The
cause is not known. The suite gives each call 60 seconds, after which the test fails and
`tests/integration/reports/hung-exec-*.log` records the processes in the container and the output of the hung command,
including the goroutine stacks Compose prints when told to quit.

## Why the matrix contains what it does

`composer.json` declares `"php": ">=8.1 <8.7"`. The matrix is every released version in that range:

| PHP | Why it is in the matrix                                                                     |
|-----|---------------------------------------------------------------------------------------------|
| 8.1 | The declared minimum. The floor is enforced at startup, so this is the oldest supported run. |
| 8.2 | Interior version.                                                                            |
| 8.3 | Interior version.                                                                            |
| 8.4 | Interior version.                                                                            |
| 8.5 | Interior version.                                                                            |
| 8.6 | The newest released version, and the day-to-day default.                                     |

A newly released version within the range goes into `E2E_PHP_MATRIX` (and into `../buildfiles/docker/e2e/versions`,
if it is not there yet); nothing else changes. The declared upper bound is the *first unsupported* version, 8.7, which
`PhpVersionGuardTest` checks is actually refused rather than merely declared.

A green single-version run proves less than it looks, and this is one of the cases where that matters: the interior
versions are here because the tool's own floor moved recently, not because any version-gated code path is known to
differ between them. Treat a green 8.6-only run as "the logic works", not as "the supported range works".

## The fixture

`tests/integration/docker/fixture/` is a small web application which answers like Akeeba Backup's JSON API: the same response
shapes, authentication rules, error statuses and endpoints, across v1, v2 and v3. It takes no backups and writes no
real archives, and it does not need to — everything the suite asserts about Remote CLI is observable from the far end
of the conversation.

Using a real Joomla site with Akeeba Backup Professional instead is not something a test suite can rely on. The
Professional package is licence-gated, so nobody could run the suite from a fresh checkout, and a real site cannot be
asked on demand to hand out a restricted API token, bury its answer in PHP warnings, or forget how to speak v3 — all of
which are behaviours the suite needs.

`control.php` is the fixture's back door. It resets state between tests, arms those behaviours, and reports every
request the server actually received. That last one is what makes assertions like "the credential never appeared in a
URL" or "the refused delete did not delete anything" statements about the world rather than about a log line.

## Tests which are skipped, and why

Four tests are skipped because they document real bugs rather than test-writing mistakes: one in the unit suite and
three in the integration suite. Each carries the diagnosis and the fix in its docblock, and each is written to pass
once the bug is fixed, so unskipping is the whole change. Two of the four are bugs in this project; two are in the
`akeeba/json-backup-api` dependency.

| Test                                              | Bug                                                                            |
|---------------------------------------------------|--------------------------------------------------------------------------------|
| `CliParsingTest::testCommandLineBeatsMergedData`  | The configuration file overrules the command line. The manual documents the opposite. |
| `HostNormalisationTest::testUnreachableHostExitsNonZero` | A network failure exits 0, so an unattended run reports success.        |
| `ConnectionTest::testTrailingJunkIsTolerated`     | In `akeeba/json-backup-api`: junk *after* the JSON is not stripped.             |
| `ProfileTest::testExportedProfileCanBeImported`   | In `akeeba/json-backup-api`: `profileimport` cannot work against a real site.   |
