#!/usr/bin/env bash
#
# The one supported way to run the test suites.
#
# It scrubs whatever a previous run left behind, brings a disposable stack up, runs PHPUnit on the host against it, and
# tears the stack down again. A run which fails or is interrupted never leaves a stack behind in an unknown state.
#
# It runs on this machine or, entirely, on a remote E2E host (--host, E2E_DOCKER_HOST or e2e.docker.host); see "Remote
# E2E hosts" in ../buildfiles/README.md.
#
# Runs under the Bash 3.2 macOS ships.
#
# @package    AkeebaRemoteCLI
# @copyright  Copyright (c)2008-2027 Nicholas K. Dionysopoulos / Akeeba Ltd
# @license    GNU General Public License version 3, or later

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${HERE}/../../.." && pwd)"

# ---------------------------------------------------------------------------------------------------------------
# Local or remote host. In remote mode everything below runs on that host instead, and e2e_remote exits with its
# status. This comes before anything which needs Docker or sets a trap. On the host the run gets a slot: its own
# staging tree, Compose project (COMPOSE_PROJECT_NAME) and port, which e2e_apply_overrides applies over .env.
# ---------------------------------------------------------------------------------------------------------------

# A linked worktree nested elsewhere has no ../buildfiles of its own: use the one next to the main repository.
buildfiles_script()
{
	local path="${PROJECT_ROOT}/../buildfiles/docker/e2e/$1"

	[ -f "${path}" ] || path="$(dirname "$(git -C "${PROJECT_ROOT}" rev-parse --path-format=absolute --git-common-dir)")/../buildfiles/docker/e2e/$1"

	if [ ! -f "${path}" ]; then
		echo "[run.sh] ERROR: buildfiles not found. Check out akeeba/buildfiles next to this repository." >&2
		exit 1
	fi

	printf '%s' "${path}"
}

E2E_REMOTE_SH="$(buildfiles_script remote.sh)"
E2E_IMAGES_SH="$(buildfiles_script images.sh)"

# shellcheck disable=SC1090
. "${E2E_REMOTE_SH}"

# shellcheck disable=SC2034  # read by remote.sh
E2E_HARNESS_DIR="${HERE}"
# shellcheck disable=SC2034
E2E_CONFIG_FILE="${HERE}/.env"
# shellcheck disable=SC2034
E2E_PORTS=(E2E_HTTP_PORT)
# shellcheck disable=SC2034
E2E_VERSION_FLAGS=("--php=" "--matrix")
# Both leave the stack up on purpose.
# shellcheck disable=SC2034
E2E_KEEP_FLAGS=(--keep-containers --no-tests)
# shellcheck disable=SC2034
E2E_RESULTS=(tests/integration/reports)
# PHPUnit runs on the host, not in a container. It is deliberately not a dependency of this project.
# shellcheck disable=SC2034
E2E_REQUIRE=(phpunit)

# The version matrix, for a run which runs its entries at the same time (--parallel): the entries are the
# arguments which select them. The list is read here as well as below: the client needs the entries before
# the run starts, and the run itself reads it from the same files, after .env, which overrides it.
# The list is read in a subshell: the configuration files' variables must not leak into this run.
E2E_MATRIX_ARGS=()
while IFS= read -r entry; do
	[ -n "${entry}" ] || continue
	E2E_MATRIX_ARGS+=("${entry}")
done < <(
	(
		if [ -f "${HERE}/.env" ]; then . "${HERE}/.env"; fi
		if [ -z "${E2E_PHP_MATRIX:-}" ]; then . "${HERE}/env.dist"; fi
		for version in ${E2E_PHP_MATRIX:-8.1 8.2 8.3 8.4 8.5 8.6}; do
			echo "--php=${version}"
		done
	)
)

e2e_remote "${BASH_SOURCE[0]}" "$@"

# ---------------------------------------------------------------------------
# Test run records: which tests ran, on which commit, and their results, in ../reports. See "Test run records" in
# ../buildfiles/README.md. On a remote host the commit is the one of the machine which launched the run.
# ---------------------------------------------------------------------------
RECORD_SH="$(dirname "${E2E_REMOTE_SH}")/../../testing/record.sh"
RECORD_JUNIT=/dev/null
if [ -f "${RECORD_SH}" ]; then
	# shellcheck source=/dev/null
	. "${RECORD_SH}"
else
	echo "[run.sh] ${RECORD_SH} not found: this test run is not recorded. Update the akeeba/buildfiles checkout next to this repository." >&2
fi
# An older buildfiles has no recorder, or one without some of these: the tests run all the same.
for record_function in record_begin record_args record_plan record_suite record_end; do
	declare -F "${record_function}" >/dev/null || eval "${record_function}() { :; }"
done
declare -F record_abort >/dev/null || record_abort() { record_end 130; }
record_begin "${PROJECT_ROOT}"
record_args "$@"

cd "${HERE}"

# ---------------------------------------------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------------------------------------------

PHP_OVERRIDE=""
RUN_MATRIX=0
SKIP_BUILD=0
KEEP_CONTAINERS=0
DOWN_ONLY=0
NO_TESTS=0
SUITE="all"
FILTER=""

usage()
{
	cat <<'USAGE'
Usage: tests/integration/docker/run.sh [options]

  --php <version>     Run Remote CLI under this PHP version (default: E2E_PHP_VERSION from .env).
  --matrix            Run the integration suite once under every PHP version in E2E_PHP_MATRIX.
  --parallel N        With --matrix, run up to N entries at the same time, each in a slot of its own.
                      Needs a remote host; see ../buildfiles/README.md.
  --suite <name>      unit, integration or all (default: all).
  --filter <pattern>  Passed straight through to PHPUnit.
  --skip-build        Do not ask images.sh to check the shared images; use them as they are.
  --keep-containers   Leave the stack up afterwards, and reuse it if it is already up.
  --no-tests          Bring the stack up and leave it up, but do not run anything.
  --down              Tear the stack down and exit.
  --host <dest>       Run on this E2E host (an SSH destination), or "local". See ../buildfiles/README.md.
  --slot <n>          On a remote host, use (or with --down, take down) this slot.
  -h, --help          This message.

With no options: run the unit suite, then scrub, bring the stack up, run the integration suite under the default PHP
version, and tear down.
USAGE
}

while [ $# -gt 0 ]; do
	case "$1" in
		--php)             PHP_OVERRIDE="$2"; shift 2 ;;
		--php=*)           PHP_OVERRIDE="${1#*=}"; shift ;;
		--matrix)          RUN_MATRIX=1; shift ;;
		--suite)           SUITE="$2"; shift 2 ;;
		--suite=*)         SUITE="${1#*=}"; shift ;;
		--filter)          FILTER="$2"; shift 2 ;;
		--filter=*)        FILTER="${1#*=}"; shift ;;
		--skip-build)      SKIP_BUILD=1; shift ;;
		--keep-containers) KEEP_CONTAINERS=1; shift ;;
		--no-tests)        NO_TESTS=1; shift ;;
		--down)            DOWN_ONLY=1; shift ;;
		# Read by e2e_remote above.
		--host|--slot|--parallel) shift 2 ;;
		--host=*|--slot=*|--parallel=*) shift ;;
		-h|--help)         usage; exit 0 ;;
		*)                 echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
	esac
done

case "${SUITE}" in
	unit|integration|all) ;;
	*) echo "Unknown suite: ${SUITE}. Use unit, integration or all." >&2; exit 2 ;;
esac

if [ "${RUN_MATRIX}" -eq 1 ] && [ -n "${PHP_OVERRIDE}" ]; then
	echo "--matrix and --php cannot be used together." >&2
	exit 2
fi

# ---------------------------------------------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------------------------------------------

if [ ! -f .env ]; then
	echo "==> Creating .env from env.dist"
	cp env.dist .env
fi

set -a
# shellcheck disable=SC1091
. ./.env
set +a

# On a remote host: this run's port, over whatever .env says.
e2e_apply_overrides

# A .env from before the shared images may lack these.
E2E_SERVER_PHP_VERSION="${E2E_SERVER_PHP_VERSION:-8.4}"
E2E_PHP_MATRIX="${E2E_PHP_MATRIX:-8.1 8.2 8.3 8.4 8.5 8.6}"
E2E_HTTP_PORT="${E2E_HTTP_PORT:-18090}"
export E2E_SERVER_PHP_VERSION E2E_PHP_MATRIX E2E_HTTP_PORT

if [ -n "${PHP_OVERRIDE}" ]; then
	E2E_PHP_VERSION="${PHP_OVERRIDE}"
fi

E2E_PHP_VERSION="${E2E_PHP_VERSION:-8.6}"
export E2E_PHP_VERSION

# The Compose project this run owns: the slot's on a remote host, otherwise the name in docker-compose.yml. The suite
# is handed it explicitly, so that it can only ever exec into this run's own CLI container.
PROJECT_NAME="${COMPOSE_PROJECT_NAME:-$(sed -n 's/^name:[[:space:]]*//p' docker-compose.yml)}"

compose()
{
	docker compose --project-name "${PROJECT_NAME}" "$@"
}

# remote.php needs the version file the PHAR build writes. It is git-ignored, so a fresh checkout or a remote host's
# staging tree has none. When it is missing, the run writes one from the build's own template, marked as the suite's,
# and removes it again when the stack goes; a stamp the build wrote is never touched.
STAMP_FILE="${PROJECT_ROOT}/remotecli/arccli_version.php"
STAMP_TEMPLATE="${PROJECT_ROOT}/build/templates/arccli_version.php"
STAMP_VERSION="0.0.0-e2e"

write_stamp()
{
	[ -f "${STAMP_FILE}" ] && return 0

	echo "==> Writing a temporary ${STAMP_FILE#"${PROJECT_ROOT}"/}"
	sed -e "s/##VERSION##/${STAMP_VERSION}/" -e "s/##DATE##/$(date -u +%Y-%m-%d)/" "${STAMP_TEMPLATE}" > "${STAMP_FILE}"
}

remove_stamp()
{
	[ -f "${STAMP_FILE}" ] && grep -q "'${STAMP_VERSION}'" "${STAMP_FILE}" && rm -f "${STAMP_FILE}"

	return 0
}

# What write_config generates describes a stack; once that stack is gone, so is the file. The bootstrap then says
# plainly that run.sh has to be used.
remove_generated()
{
	rm -f "${PROJECT_ROOT}/tests/config.php"
	remove_stamp
}

# ---------------------------------------------------------------------------------------------------------------
# Teardown. Every exit path (success, failure, an error under set -e, Ctrl-C, kill) ends here.
# ---------------------------------------------------------------------------------------------------------------

FINISHED=0
# Set just before this invocation brings a stack up, so that an interrupted `compose up` is still cleaned up, and an
# early exit (--help, a bad option, --down) never touches a stack it did not start.
STACK_UP=0

finish()
{
	FINISHED=1
	exit "$1"
}

# shellcheck disable=SC2329  # the EXIT trap
on_exit()
{
	local status=$?

	trap - EXIT
	# Until the record is written; the teardown below may be interrupted, as ever.
	trap '' INT TERM

	# Bash 3.2 hands the EXIT trap $? = 0 after a fatal shell error, such as a failed ${VAR:?} check, and then exits
	# with the trap's own status: a run which did not end through finish() has failed.
	[ "${status}" -ne 0 ] || [ "${FINISHED}" -eq 1 ] || status=1

	# The suites which were cut short, or never got their turn
	record_abort
	trap - INT TERM

	if [ "${STACK_UP}" -eq 0 ]; then
		remove_stamp
		exit "${status}"
	fi

	if [ "${KEEP_CONTAINERS}" -eq 1 ] || [ "${NO_TESTS}" -eq 1 ]; then
		echo "==> Leaving the stack up."
		echo "    Fixture:   http://127.0.0.1:${E2E_HTTP_PORT}/"
		echo "    Re-run:    tests/integration/docker/run.sh --keep-containers --skip-build [--filter ...]"
		echo "    Tear down: tests/integration/docker/run.sh --down"

		exit "${status}"
	fi

	echo "==> Tearing the stack down"
	compose down --volumes --remove-orphans --timeout 5 >/dev/null 2>&1 \
		|| echo "==> docker compose down failed; the next run scrubs it." >&2

	remove_generated

	exit "${status}"
}

trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

scrub()
{
	echo "==> Scrubbing any previous stack"
	compose down --volumes --remove-orphans --timeout 5 >/dev/null 2>&1 || true
}

if [ "${DOWN_ONLY}" -eq 1 ]; then
	scrub
	remove_generated
	finish 0
fi

# What is about to run. The versions are added when each suite starts.
if [ "${NO_TESTS}" -eq 0 ]; then
	case "${SUITE}" in
		all) record_plan unit integration ;;
		*)   record_plan "${SUITE}" ;;
	esac
fi

# ---------------------------------------------------------------------------------------------------------------
# Preflight
# ---------------------------------------------------------------------------------------------------------------

if [ "${SUITE}" != "unit" ] || [ "${NO_TESTS}" -eq 1 ]; then
	if ! docker info >/dev/null 2>&1; then
		echo "Docker is not running. Start Docker and try again." >&2
		finish 1
	fi
fi

if [ "${NO_TESTS}" -eq 0 ] && ! command -v phpunit >/dev/null 2>&1; then
	cat >&2 <<'MISSING'
PHPUnit is not on your PATH.

It is deliberately not a dependency of this project — the PHAR we ship must not carry a test framework inside it — so
install it globally and make sure Composer's global bin directory is on your PATH:

    composer global require phpunit/phpunit
    export PATH="$PATH:$(composer global config bin-dir --absolute)"
MISSING
	finish 1
fi

# A fresh checkout has no vendor folder, and a remote host's slot keeps the one of an earlier run, which may not match
# composer.lock any more. composer.json pins the platform, so what is installed does not depend on this machine's PHP.
if command -v composer >/dev/null 2>&1; then
	echo "==> Installing the Composer dependencies"
	(cd "${PROJECT_ROOT}" && composer install --no-interaction --no-progress) || finish 1
elif [ ! -f "${PROJECT_ROOT}/remotecli/vendor/autoload.php" ]; then
	echo "Composer dependencies are not installed, and there is no composer here to install them." >&2
	finish 1
fi

# Every PHP version used must be ready before anything is brought up. images.sh builds an image only when it is
# missing or its inputs changed, so this costs nothing once the images exist. The fixture and the CLI are ensured
# separately: they are different tags whenever their PHP versions differ.
ensure_images()
{
	local version

	if [ "${SKIP_BUILD}" -eq 1 ]; then
		for version in "${E2E_SERVER_PHP_VERSION}" "$@"; do
			docker image inspect "akeeba-e2e/php-apache:${version}" >/dev/null 2>&1 && continue

			echo "akeeba-e2e/php-apache:${version} does not exist; run once without --skip-build." >&2

			return 1
		done

		return 0
	fi

	echo "==> Ensuring the shared images"
	"${E2E_IMAGES_SH}" ensure php-apache "${E2E_SERVER_PHP_VERSION}" || return 1

	for version in "$@"; do
		"${E2E_IMAGES_SH}" ensure php-apache "${version}" || return 1
	done
}

# The suite reads its connection details from here. It is generated, and git-ignored, so that the committed
# config.dist.php stays the documentation of what the settings are.
write_config()
{
	cat > "${PROJECT_ROOT}/tests/config.php" <<CONFIG
<?php
/**
 * GENERATED by tests/integration/docker/run.sh. Do not edit: your changes will be overwritten on the next run.
 *
 * Edit tests/integration/docker/.env instead, or tests/config.dist.php for the defaults.
 */

return [
	'compose'         => ['docker', 'compose', '--project-directory', '${HERE}', '--project-name', '${PROJECT_NAME}'],
	'service'         => 'cli',
	'site'            => 'http://www.example.test',
	'solo'            => 'http://solo.example.test/remote.php',
	'control'         => 'http://127.0.0.1:${E2E_HTTP_PORT}/control.php',
	'secret'          => '${E2E_SECRET}',
	'token'           => '${E2E_TOKEN}',
	'restrictedToken' => '${E2E_RESTRICTED_TOKEN}',
	'phpVersion'      => '${E2E_PHP_VERSION}',
];
CONFIG
}

# service_runs <service> <image>: the service is running, from that image.
service_runs()
{
	[ "$(compose ps --status running --format '{{.Image}}' "$1" 2>/dev/null)" = "$2" ]
}

# A kept stack is reused only if it runs the PHP versions this run asks for.
stack_is_up()
{
	service_runs web "akeeba-e2e/php-apache:${E2E_SERVER_PHP_VERSION}" \
		&& service_runs cli "akeeba-e2e/php-apache:${E2E_PHP_VERSION}"
}

# ---------------------------------------------------------------------------------------------------------------
# Running a suite
# ---------------------------------------------------------------------------------------------------------------

REPORTS_DIR="${PROJECT_ROOT}/tests/integration/reports"
SUMMARY=""
# Whether any suite ran a test. With --filter, a suite the pattern does not reach runs nothing, which is fine as long as
# some other suite ran something.
ANY_RAN=0
# PHPUnit colours its summary. BSD sed has no \x1b.
ESC="$(printf '\033')"

# run_suite <unit|integration> <label> <phpunit configuration>: runs it on the host, and fails a run which ran nothing.
run_suite()
{
	local suite="$1" label="$2" configuration="$3" log status=0 line tests assertions skipped
	local -a phpunit_args=(--configuration "${PROJECT_ROOT}/${configuration}"
		--log-junit "${REPORTS_DIR}/${label}.xml")

	[ -n "${FILTER}" ] && phpunit_args+=(--filter "${FILTER}")

	mkdir -p "${REPORTS_DIR}"
	log="${REPORTS_DIR}/${label}.log"

	# The record is made from the same JUnit XML. Never from the one an earlier run left there.
	rm -f "${REPORTS_DIR}/${label}.xml"
	record_suite "${suite}"
	# shellcheck disable=SC2034  # read by record_end
	RECORD_JUNIT="${REPORTS_DIR}/${label}.xml"

	echo "==> The ${label} suite"
	(cd "${PROJECT_ROOT}" && phpunit "${phpunit_args[@]}") 2>&1 | tee "${log}" || status=$?
	record_end "${status}"

	# "OK (12 tests, 34 assertions)", or "Tests: 12, Assertions: 34, Skipped: 1." after anything but a clean pass.
	line="$(sed "s/${ESC}\[[0-9;]*m//g" "${log}" | grep -E '^(OK \([0-9]+ tests?, [0-9]+ assertions?\)|Tests: [0-9]+, Assertions: [0-9]+)' | tail -n 1 || true)"
	tests="$(printf '%s' "${line}" | sed -nE 's/^OK \(([0-9]+) tests?.*/\1/p; s/^Tests: ([0-9]+),.*/\1/p')"
	assertions="$(printf '%s' "${line}" | sed -nE 's/.*[ (]([0-9]+) assertions?\).*/\1/p; s/.*Assertions: ([0-9]+).*/\1/p')"
	skipped="$(printf '%s' "${line}" | sed -nE 's/.*Skipped: ([0-9]+).*/\1/p')"

	# A --filter aimed at one suite matches nothing in the other: PHPUnit says so and exits 0.
	if [ "${status}" -eq 0 ] && [ -n "${FILTER}" ] && [ -z "${line}" ] \
		&& grep -q 'No tests executed!' "${log}"; then
		SUMMARY="${SUMMARY}    ${label}: no tests match --filter"$'\n'

		return 0
	fi

	[ -z "${tests}" ] || [ "${tests}" -eq 0 ] || ANY_RAN=1

	if [ "${status}" -eq 0 ] && { [ -z "${tests}" ] || [ "${tests}" -eq 0 ] || [ "${assertions:-0}" -eq 0 ] \
		|| [ "${skipped:-0}" -ge "${tests}" ]; }; then
		echo "==> The ${label} suite ran nothing; that is not a pass." >&2
		status=1
	fi

	SUMMARY="${SUMMARY}    ${label}: $([ "${status}" -eq 0 ] && echo passed || echo FAILED) — ${line:-no PHPUnit summary}"$'\n'

	return "${status}"
}

# The unit suite loads the application in-process, under the host's PHP, and needs no stack. It runs once, whatever
# the matrix: the matrix varies the PHP version Remote CLI runs under, which is the CLI container's.
run_unit()
{
	echo ""
	echo "============================================================"
	echo "  Unit suite under the host's PHP $(php -r 'echo PHP_VERSION;')"
	echo "============================================================"

	RECORD_FACTS=("php=$(php -r 'echo PHP_VERSION;')")
	run_suite unit unit phpunit.xml
}

# One integration run, with Remote CLI under one PHP version.
run_one()
{
	local php_version="$1" exact

	RECORD_FACTS=("php=${php_version}")
	[ "${NO_TESTS}" -eq 1 ] || record_plan integration

	echo ""
	echo "============================================================"
	echo "  Integration suite, Remote CLI under PHP ${php_version}"
	echo "============================================================"

	export E2E_PHP_VERSION="${php_version}"

	write_stamp

	# Reuse a stack only when explicitly asked to, and only when it is genuinely up. Otherwise scrub, always.
	if [ "${KEEP_CONTAINERS}" -eq 1 ] && stack_is_up; then
		echo "==> Reusing the stack which is already up"
	else
		scrub

		echo "==> Bringing the stack up"
		STACK_UP=1
		compose up --detach --wait web cli || return 1
	fi

	STACK_UP=1
	write_config

	exact="$(compose exec -T cli php -r 'echo PHP_VERSION;' </dev/null)" || exact=""
	RECORD_FACTS=("php=${exact:-${php_version}}")
	echo "==> Remote CLI is running under PHP ${exact:-(unknown)}"

	if [ "${NO_TESTS}" -eq 1 ]; then
		echo "==> The stack is up. Not running anything (--no-tests)."

		return 0
	fi

	run_suite integration "integration-php${php_version}" phpunit-integration.xml
}

print_summary()
{
	[ -n "${SUMMARY}" ] || return 0

	echo ""
	echo "==> Summary"
	printf '%s' "${SUMMARY}"
}

# A --filter which matches nothing in any suite is a mistyped pattern, not a pass.
check_filter_matched()
{
	[ "${NO_TESTS}" -eq 0 ] && [ -n "${FILTER}" ] && [ "${ANY_RAN}" -eq 0 ] || return 0

	echo ""
	echo "==> No test in any suite matches --filter ${FILTER}; that is not a pass." >&2
	failed="${failed} filter"
}

# ---------------------------------------------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------------------------------------------

failed=""

if [ "${NO_TESTS}" -eq 0 ] && [ "${SUITE}" != "integration" ]; then
	run_unit || failed="${failed} unit"
fi

if [ "${SUITE}" = "unit" ] && [ "${NO_TESTS}" -eq 0 ]; then
	print_summary
	check_filter_matched
	[ -z "${failed}" ] || finish 1
	finish 0
fi

if [ "${RUN_MATRIX}" -eq 1 ]; then
	versions="${E2E_PHP_MATRIX}"
else
	versions="${E2E_PHP_VERSION}"
fi

# shellcheck disable=SC2086  # a space-separated list
ensure_images ${versions} || finish 1

# The legs run one after the other, in this process and on this machine: on a remote host the whole matrix is one run
# in one slot.
for version in ${versions}; do
	run_one "${version}" || failed="${failed} PHP-${version}"
	# A stack which did not come up: its suite never started
	record_abort
done

print_summary
check_filter_matched

if [ -n "${failed}" ]; then
	echo ""
	echo "==> FAILED:${failed}"
	finish 1
fi

if [ "${NO_TESTS}" -eq 0 ]; then
	echo ""
	echo "==> Passed: $([ "${SUITE}" = "integration" ] || printf 'unit, ')integration under PHP ${versions}"
fi

finish 0
