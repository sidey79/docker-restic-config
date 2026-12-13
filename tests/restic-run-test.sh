#!/bin/sh
set -eu

# Tests for the manual restic helper. The mock docker does not start a
# container. It runs the generated container script with a mock restic instead,
# so the tests see the restic command line that would run in the container.

repo_dir="$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)"
test_dir="$(mktemp -d /tmp/restic-run-test.XXXXXX)"
trap 'rm -rf "${test_dir}"' EXIT HUP INT TERM
mkdir -p "${test_dir}/bin" "${test_dir}/config" "${test_dir}/stack/jobs" \
  "${test_dir}/container/bin"
touch "${test_dir}/stack/docker-compose.yml"

cat > "${test_dir}/stack/jobs/demo.env" <<'JOB'
RESTIC_REPOSITORY=sftp:host:/repo/demo
RESTIC_TAG=demotag
BACKUP_PATHS="/source/1"
RESTIC_CONTAINER_BACKUP_SOURCE_1=/srv/demo
PRE_BACKUP_COMMAND='"${REPO_DIR}/scripts/never-called.sh"'
JOB

cat > "${test_dir}/config/systemd.env" <<ENV
# comment
STACK_DIR=${test_dir}/stack
COMPOSE_FILE=${test_dir}/stack/docker-compose.yml
COMPOSE_PROJECT_NAME=restictest
ENV
# A password with characters that a shell would interpret.
cat > "${test_dir}/config/secrets.env" <<'ENV'
RESTIC_PASSWORD="pa$$ w&rd #1 (x)"
ENV

# Prints a marker line on stdout so a test can tell restic output from noise.
cat > "${test_dir}/container/bin/restic" <<'MOCK'
#!/bin/sh
{
  echo "repository=${RESTIC_REPOSITORY:-} cache=${RESTIC_CACHE_DIR:-}"
  for arg in "$@"; do echo "arg=${arg}"; done
} > "${MOCK_RESTIC_LOG:?}"
echo "restic-out $*"
exit "${MOCK_RESTIC_STATUS:-0}"
MOCK
chmod 0755 "${test_dir}/container/bin/restic"

cat > "${test_dir}/bin/docker" <<'MOCK'
#!/bin/sh
{
  echo "password=${RESTIC_PASSWORD:-}"
  echo "source1=${RESTIC_CONTAINER_BACKUP_SOURCE_1:-}"
  echo "cache_dir=${RESTIC_CACHE_DIR:-}"
  echo "restore_dir=${RESTIC_RESTORE_DIR:-}"
  echo "docker=$*"
} > "${MOCK_DOCKER_LOG:?}"
while [ "$#" -gt 0 ] && [ "$1" != "restic-job" ]; do shift; done
[ "${1:-}" = "restic-job" ] && [ "${2:-}" = "-c" ] || { echo "Unexpected docker invocation" >&2; exit 64; }
shift 2
script="$(printf '%s' "$1" | sed "s#/jobs/#${MOCK_JOBS_DIR:?}/#")"
shift
PATH="${MOCK_CONTAINER_BIN:?}:${PATH}" exec sh -c "${script}" "$@"
MOCK
chmod 0755 "${test_dir}/bin/docker"

unset RESTIC_CACHE_DIR RESTIC_RESTORE_DIR MOCK_RESTIC_STATUS
case_name=""
status=0

run_helper() {
  case_name="$1"
  shift
  rm -f "${test_dir}/docker.log" "${test_dir}/restic.log"
  set +e
  env -u STACK_DIR -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u RESTIC_PASSWORD -u JOB_DIR \
    PATH="${test_dir}/bin:${PATH}" \
    CONFIG_DIR="${test_dir}/config" \
    MOCK_DOCKER_LOG="${test_dir}/docker.log" \
    MOCK_RESTIC_LOG="${test_dir}/restic.log" \
    MOCK_JOBS_DIR="${test_dir}/stack/jobs" \
    MOCK_CONTAINER_BIN="${test_dir}/container/bin" \
    MOCK_RESTIC_STATUS="${MOCK_RESTIC_STATUS:-0}" \
    "${repo_dir}/scripts/restic-run.sh" "$@" \
    >"${test_dir}/${case_name}.out" 2>"${test_dir}/${case_name}.err"
  status=$?
  set -e
}

fail() {
  echo "FAIL (${case_name}): $*" >&2
  echo "--- stdout" >&2
  cat "${test_dir}/${case_name}.out" >&2 || true
  echo "--- stderr" >&2
  cat "${test_dir}/${case_name}.err" >&2 || true
  exit 1
}

expect_status() {
  [ "${status}" -eq "$1" ] || fail "expected exit status $1, got ${status}"
}

restic_args() {
  grep '^arg=' "${test_dir}/restic.log" | sed 's/^arg=//' | tr '\n' '|' | sed 's/|$//'
}

# Command line, repository, password and compose parameters.
run_helper snapshots demo snapshots --tag demotag
expect_status 0
[ "$(restic_args)" = "snapshots|--tag|demotag" ] || fail "restic arguments: '$(restic_args)'"
grep -q '^repository=sftp:host:/repo/demo cache=/cache$' "${test_dir}/restic.log" \
  || fail "repository or cache directory not passed to restic"
grep -qF 'password=pa$$ w&rd #1 (x)' "${test_dir}/docker.log" || fail "password not taken literally"
grep -q "^source1=/srv/demo$" "${test_dir}/docker.log" || fail "job sources not passed to compose"
grep -q '^cache_dir=/opt/docker/restic/cache$' "${test_dir}/docker.log" || fail "cache default missing"
grep -q '^restore_dir=/opt/docker/restic/restore$' "${test_dir}/docker.log" || fail "restore default missing"
grep -q -- "--project-name restictest" "${test_dir}/docker.log" || fail "project name missing"
grep -q -- "--project-directory ${test_dir}/stack" "${test_dir}/docker.log" || fail "project directory missing"
grep -q -- "-f ${test_dir}/stack/docker-compose.yml" "${test_dir}/docker.log" || fail "compose file missing"
grep -q -- "run --rm -T restic-job" "${test_dir}/docker.log" || fail "run flags missing"

# stdout is only the restic output: no banner, so it works in a pipeline.
[ "$(cat "${test_dir}/snapshots.out")" = "restic-out snapshots --tag demotag" ] \
  || fail "stdout is not exactly the restic output"
if grep -qF 'w&rd' "${test_dir}/snapshots.err" "${test_dir}/snapshots.out"; then fail "password leaked into the output"; fi

# Arguments with spaces and shell characters reach restic unchanged.
run_helper quoting demo restore latest --target /restore --include '/source/1/my dir/$x;y'
expect_status 0
[ "$(restic_args)" = 'restore|latest|--target|/restore|--include|/source/1/my dir/$x;y' ] \
  || fail "arguments changed: '$(restic_args)'"

# The exit status of restic is passed on.
MOCK_RESTIC_STATUS=3; export MOCK_RESTIC_STATUS
run_helper status demo check
unset MOCK_RESTIC_STATUS
expect_status 3

# Settings from the environment win over the files.
RESTIC_CACHE_DIR=/custom/cache; export RESTIC_CACHE_DIR
run_helper envwins demo snapshots
unset RESTIC_CACHE_DIR
expect_status 0
grep -q "^cache_dir=/custom/cache$" "${test_dir}/docker.log" || fail "environment value did not win over the default"

# Usage and input errors never reach docker.
run_helper nocommand demo
expect_status 64
[ ! -f "${test_dir}/docker.log" ] || fail "docker must not be called without a command"

run_helper badname 'demo;rm' snapshots
expect_status 64
[ ! -f "${test_dir}/docker.log" ] || fail "docker must not be called for an invalid job name"

run_helper nojob unknown snapshots
expect_status 66
[ ! -f "${test_dir}/docker.log" ] || fail "docker must not be called for an unknown job"
grep -q "Job file not found" "${test_dir}/nojob.err" || fail "missing error message"

echo "restic-run tests passed"
