#!/bin/sh
set -eu

# Runs one restic command against the repository of a backup job, for manual
# checks such as listing snapshots, comparing a file with its backup or
# restoring.
#
# The command goes through the same Compose service as the scheduled backup, so
# it uses the same restic version, SSH key, host key pinning and cache. The
# repository password and the stack location come from the files the systemd
# units use (/etc/docker-restic-config/systemd.env and secrets.env), not from
# Portainer's stack environment.
#
# Unlike restic-repo-repair.sh this script writes no banner and no log file:
# stdout is exactly the restic output, so it can be used in a pipeline, for
# example to compare a backed-up file with its source.

usage() {
  cat >&2 <<USAGE
Usage: $0 <job-name> <restic-command> [arguments]

Examples:
  $0 n8n snapshots
  $0 n8n ls --long latest
  $0 n8n dump latest /source/1/db/latest.sql | sha256sum
  $0 n8n restore latest --target /restore --include /source/1/meta

The repository, password and cache are set for you. The command runs as root,
so the script uses sudo when the configuration is not readable by the caller.
Inside the container the job's sources are mounted at /source/1, /source/2 and
/source/3, and /restore is the restore directory.
USAGE
  exit 64
}

job_name="${1:-}"
[ -n "${job_name}" ] && [ "$#" -ge 2 ] || usage
case "${job_name}" in
  *[!A-Za-z0-9_-]*) echo "Invalid job name: ${job_name}" >&2; exit 64 ;;
esac
shift

script="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)/$(basename -- "$0")"
config_dir="${CONFIG_DIR:-/etc/docker-restic-config}"

if [ -e "${config_dir}/secrets.env" ] && [ ! -r "${config_dir}/secrets.env" ]; then
  if [ "$(id -u)" -ne 0 ] && command -v sudo >/dev/null 2>&1; then
    exec sudo -- env "CONFIG_DIR=${config_dir}" "${script}" "${job_name}" "$@"
  fi
  echo "Cannot read ${config_dir}/secrets.env. Run this script as root (sudo)." >&2
  exit 77
fi

# Same parsing as systemd's EnvironmentFile (and restic-repo-repair.sh): no
# shell evaluation, so a password with $, #, & or spaces is taken literally.
# Values that are already set in the environment win.
for env_file in "${config_dir}/systemd.env" "${config_dir}/secrets.env"; do
  [ -r "${env_file}" ] || continue
  while IFS= read -r line || [ -n "${line}" ]; do
    case "${line}" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) continue ;;
    esac
    name="${line%%=*}"
    value="${line#*=}"
    case "${value}" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac
    case "${name}" in
      *[!A-Za-z0-9_]*|'') continue ;;
    esac
    if eval "[ -z \"\${${name}+set}\" ]"; then
      export "${name}=${value}"
    fi
  done < "${env_file}"
done

stack_dir="${STACK_DIR:?STACK_DIR must be set in ${config_dir}/systemd.env or the environment}"
compose_file="${COMPOSE_FILE:?COMPOSE_FILE must be set in ${config_dir}/systemd.env or the environment}"
compose_project_name="${COMPOSE_PROJECT_NAME:-restic}"
: "${RESTIC_PASSWORD:?RESTIC_PASSWORD must be set in ${config_dir}/secrets.env or the environment}"

job_dir="${JOB_DIR:-${stack_dir}/jobs}"
job_file="${job_dir}/${job_name}.env"
if [ ! -r "${job_file}" ]; then
  echo "Job file not found or not readable: ${job_file}" >&2
  exit 66
fi

# The job file selects the repository and the sources mounted into the
# container, as it does for the scheduled run.
REPO_DIR="$(CDPATH= cd -- "$(dirname -- "${script}")/.." && pwd)"
export REPO_DIR
set -a
# shellcheck disable=SC1090
. "${job_file}"
set +a

: "${RESTIC_REPOSITORY:?RESTIC_REPOSITORY must be set in ${job_file}}"

# docker-compose.yml needs both directories; these are the defaults of
# .env.example.
export RESTIC_CACHE_DIR="${RESTIC_CACHE_DIR:-/opt/docker/restic/cache}"
export RESTIC_RESTORE_DIR="${RESTIC_RESTORE_DIR:-/opt/docker/restic/restore}"

# In the container: $0 is the job name, "$@" is the restic command line.
container_script='. "/jobs/$0.env"; export RESTIC_REPOSITORY RESTIC_CACHE_DIR=/cache; exec restic "$@"'

exec docker compose \
  --project-name "${compose_project_name}" \
  --project-directory "${stack_dir}" \
  -f "${compose_file}" \
  run --rm -T restic-job -c "${container_script}" "${job_name}" "$@"
