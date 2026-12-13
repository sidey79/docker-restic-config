# Restic backup stack

Central Restic stack for host and Docker application backups.

The stack replaces the central Duplicati container model with one generic Restic
one-shot runner. Each backup source is configured as its own job in `jobs/*.env`,
including its own repository, tag and timer, and is started with
`docker compose run --rm` from centrally installed host-level systemd timers.

## Layout

- `docker-compose.yml`: central Restic service
- `scripts/restic-job.sh`: generic backup, retention and check workflow
- `scripts/restic-run.sh`: run one restic command against the repository of a job
- `scripts/restic-repo-repair.sh`: check and repair the repository of one job
- `jobs/*.env`: per-job repository, source and retention settings
- `systemd/`: central systemd service and timer template
- `.env.example`: source paths, repository target and retention settings
- `tests/`: shell tests for the orchestrator and the pre-backup hooks
- `renovate.json`: dependency update configuration

The tests mock `docker` and `curl` through `PATH` and need no running stack. The
`shell-tests` CI job runs them on every pull request; run them locally with:

```sh
for test in tests/*.sh; do sh "${test}"; done
```

## Setup

Create the local directories used by the stack:

```sh
mkdir -p /opt/docker/restic/cache /opt/docker/restic/restore /opt/docker/restic/repository /opt/docker/restic/output
```

Configure the variables from `.env` in Portainer's stack environment and set
`RESTIC_PASSWORD` there. The stack does not mount a password file so that
Portainer can deploy it without pre-existing sidecar secret files.

When jobs are started through the host-level systemd units, Portainer's
internal stack environment is not available to systemd. Put secrets needed by
Compose, especially `RESTIC_PASSWORD`, into `/etc/docker-restic-config/secrets.env`
on the host. Non-secret runtime settings such as `N8N_BACKUP_WEBHOOK_URL` are
written to `/etc/docker-restic-config/systemd.env`; the default webhook URL is
`https://127.0.0.1:5678/webhook/restic/status`. The installer creates
`secrets.env` as root-only placeholder if it does not exist.

Service-specific job files set their own repository target. Current jobs are
`ansible-docker`, `authelia`, `bitwarden`, `brain-mcp-lake`, `ecodms`, `etc`,
`fhem`, `n8n`, `paperless`, `pictures`, `portainer`, `rootca`, `wordpress` and
`z2m`. The Root-CA job backs up /opt/docker/rootca, including its private keys,
to its own repository. Paperless is configured in
`jobs/paperless.env` and additionally defines host-side pre/post commands.

`RESTIC_SSH_DIR` is configured in the stack environment and mounted read-only to
`/root/.ssh` inside the Restic container. The stack provides `/etc/ssh/ssh_config.d/tiffy.conf` as an inline Compose config
for `tiffy` on port `2222` with user `sbackupftp` and key
`/root/.ssh/id.key`. The mounted SSH directory must contain that private key and
the stack pins the ED25519 host key through `/etc/restic/known_hosts` with
`StrictHostKeyChecking yes`.

### Run a job manually

Portainer injects `RESTIC_PASSWORD` and the runtime paths only into the stack it
deploys. A `docker compose run` from a shell on the host does not see them, so
the Restic container starts without a repository password and the repository
cannot be opened.

On the host the password comes from `/etc/docker-restic-config/secrets.env`.
The systemd timers read the same file (see above), so it is also the right
place for manual runs. If the password exists only in Portainer, add the same
value there once (the installer creates the file as a root-only placeholder
with mode 0600):

```sh
sudoedit /etc/docker-restic-config/secrets.env   # line: RESTIC_PASSWORD=...
```

#### Restic commands against a job's repository

`scripts/restic-run.sh <job> <restic-command> [arguments]` runs one restic
command with the repository, password, SSH key and cache of that job. It reads
`systemd.env`, `secrets.env` and `jobs/<job>.env` itself and uses `sudo` when
the configuration is not readable for your user, so it works from a normal
shell:

```sh
cd /opt/docker/portainer-compose-unpacker/stacks/restic/docker-restic-config

./scripts/restic-run.sh n8n snapshots
./scripts/restic-run.sh n8n ls --long latest
./scripts/restic-run.sh n8n check
./scripts/restic-run.sh n8n stats latest --mode raw-data
./scripts/restic-run.sh n8n restore latest --target /restore --include /source/1/meta
```

The standard output of the script is exactly the restic output and the exit
status is passed on, so it works in pipelines. `docker compose` itself may still
write warnings to standard error, for example that `RESTIC_KEEP_DAILY` is not
set; they are harmless because the job files define the retention.

For example, to check that the backed-up dump is identical to the file on the
host (run no backup in between):

```sh
sudo sha256sum /srv/backup/zeus/n8n/db/latest.sql
./scripts/restic-run.sh n8n dump latest /source/1/db/latest.sql | sha256sum
```

Inside the container the job's sources appear at `/source/1`, `/source/2` and
`/source/3`, as in the job file, and `/restore` is the restore directory
(`RESTIC_RESTORE_DIR`, default `/opt/docker/restic/restore`). The script
parses `secrets.env` like systemd does, without a shell, so a password with
characters such as `$`, `#`, `&` or spaces is taken literally.

To repair a damaged repository use `restic-repo-repair.sh`; it adds a banner and
a log file and is therefore not meant for pipelines.

#### Test a whole job

To test a job exactly as the timer runs it, including the host-side hooks and
the notification, start the service:

```sh
sudo systemctl start restic-backup@paperless.service
journalctl -u restic-backup@paperless.service -f
```

The service reads `RESTIC_PASSWORD` from `/etc/docker-restic-config/secrets.env`,
not from Portainer. If that file does not contain the password, the timers fail
for the same reason as a manual command without it.

#### Run Compose yourself

The restic part of a backup (backup, retention and check) can be started
without the hooks. `PRE_BACKUP_COMMAND` (for example database dumps, the
Portainer API backup or stopping a container) and `POST_BACKUP_COMMAND` (for
example restarting it) are executed by `scripts/systemd-backup-job.sh`, not by
the container. Run on its own, the command below backs up whatever dump file is
already there, which may be old. Prepare a root shell that loads the host
configuration (bash). The file is readable by root only, so a normal shell
cannot source it:

```sh
sudo -s
cd /opt/docker/portainer-compose-unpacker/stacks/restic/docker-restic-config

set -a
. /etc/docker-restic-config/systemd.env
. /etc/docker-restic-config/secrets.env
: "${RESTIC_CACHE_DIR:=/opt/docker/restic/cache}"
: "${RESTIC_RESTORE_DIR:=/opt/docker/restic/restore}"
set +a

set -a
. jobs/paperless.env
set +a
docker compose run --rm restic-job /scripts/restic-job.sh paperless
```

`systemd.env` sets `COMPOSE_FILE`, `COMPOSE_PROJECT_NAME` and the output
directory as for the timers. The two directories are not part of
`systemd.env`; the defaults are those from `.env.example`, so adjust them if the
stack environment sets other values. The variables, including the password,
exist only in this shell; leave it with `exit` when you are done.

Sourcing `secrets.env` in a shell treats it as a shell script. If the password
contains characters that a shell interprets (`$`, `#`, `&`, quotes, spaces),
the value arrives wrong or empty; use `scripts/restic-run.sh`, which parses
the file like systemd, instead.

If you do not want the password on disk, leave out the line
`. /etc/docker-restic-config/secrets.env` in the block above and type the
password instead (copy it from the stack environment in Portainer). It is read
without echo and stays out of the shell history. The systemd timers still need
the password in `secrets.env`:

```sh
read -r -s -p 'RESTIC_PASSWORD: ' RESTIC_PASSWORD; echo
export RESTIC_PASSWORD
```

## systemd installation

Backup timers are maintained centrally in this repository. Job files that define
`SYSTEMD_ON_CALENDAR` get a matching `restic-backup@<job>.timer` during
installation.

Install or update the central service and timers:

```sh
sudo ./scripts/install-systemd-units.sh
```

By default the installer writes:

- `/etc/systemd/system/restic-backup@.service`
- `/etc/systemd/system/restic-backup@<job>.timer`
- `/etc/docker-restic-config/systemd.env`

The generated `systemd.env` pins `COMPOSE_PROJECT_NAME=restic` so host-level
manual runs and timer runs reuse the existing `restic_default` Docker network.

`CONFIG_DIR` changes the location of `systemd.env`; the installer also renders
the matching `EnvironmentFile=` path into `restic-backup@.service`.

Set `ENABLE_TIMERS=0` to install timer unit files without enabling them:

```sh
sudo ENABLE_TIMERS=0 ./scripts/install-systemd-units.sh
```

Use `JOBS` to render only selected job timers. This installs only the Paperless
timer unit file and leaves it disabled:

```sh
sudo JOBS=paperless ENABLE_TIMERS=0 ./scripts/install-systemd-units.sh
```

If the deployed Portainer stack lives somewhere else, pass its path explicitly:

```sh
sudo STACK_DIR=/opt/docker/portainer-compose-unpacker/stacks/restic/docker-restic-config \
  ./scripts/install-systemd-units.sh
```

## Updating existing timers after repository updates

If your host already has `restic-backup@*.timer` units from an older checkout,
update only those existing timers after pulling a new repository version:

```sh
cd /opt/docker/portainer-compose-unpacker/stacks/restic/docker-restic-config
git pull --ff-only
sudo UPDATE_EXISTING_ONLY=1 ./scripts/install-systemd-units.sh
```

If your stack checkout lives somewhere else, pass it explicitly so
`/etc/docker-restic-config/systemd.env` points to the correct Compose project:

```sh
sudo STACK_DIR=/your/stack/path ./scripts/install-systemd-units.sh
```

If you only want a subset of jobs enabled on this host, rerun with `JOBS`:

```sh
sudo JOBS="paperless n8n" ./scripts/install-systemd-units.sh
```

`UPDATE_EXISTING_ONLY=1` can be combined with `JOBS` to update the intersection
of both selectors (only listed jobs that already have timer unit files):

```sh
sudo UPDATE_EXISTING_ONLY=1 JOBS="paperless n8n" ./scripts/install-systemd-units.sh
```

If you only want to create timer files without enabling them, use `ENABLE_TIMERS=0`:

```sh
sudo JOBS="paperless n8n" ENABLE_TIMERS=0 ./scripts/install-systemd-units.sh
```

The installer creates or updates matching unit files and enables selected
timers, but it does not remove stale timer units from jobs that no longer
exist or should no longer run. Disable and remove obsolete timers manually:

```sh
sudo systemctl disable --now restic-backup@oldjob.timer
sudo rm -f /etc/systemd/system/restic-backup@oldjob.timer
sudo systemctl daemon-reload
```

Verify the final state:

```sh
systemctl list-timers 'restic-backup@*.timer'
systemctl status restic-backup@paperless.timer
```

## Repairing a damaged repository

The scheduled job ends with `restic check`, which verifies the repository
structure but does not read the pack files back. A pack that was truncated or
corrupted on the remote disk is only found by `restic check --read-data`.

`scripts/restic-repo-repair.sh <job> <step>` runs the commands for such a case
through the same Compose service as the scheduled backup. It reads the stack
location and `RESTIC_PASSWORD` from `/etc/docker-restic-config/`, so it has to
run as root. Every run is appended to `${RESTIC_OUTPUT_DIR}/<job>-repair.log`.

Fix the storage problem on the remote host first, and keep a copy of the
repository directory if the disk still allows it. Then:

```sh
job=n8n
sudo systemctl stop "restic-backup@${job}.timer"

# 0. Optional: verify single packs that are already suspected. Read-only and
#    downloads only these packs. An intact pack does not prove that the rest
#    of the repository is intact.
sudo ./scripts/restic-repo-repair.sh "${job}" check-pack <pack-id> [<pack-id>...]

# 1. Find the damaged packs. Read-only.
sudo ./scripts/restic-repo-repair.sh "${job}" check

# 2. Salvage the readable blobs of the packs that step 1 reported.
sudo ./scripts/restic-repo-repair.sh "${job}" repair-packs <pack-id> [<pack-id>...]

# 3. Re-read all source files, so blobs that still exist on this host are
#    uploaded again.
sudo ./scripts/restic-repo-repair.sh "${job}" backup-force

# 4. Verify. If this reports no errors, the repair is complete.
sudo ./scripts/restic-repo-repair.sh "${job}" check

# 5. Only if step 4 still reports missing blobs: old snapshots reference data
#    that no longer exists anywhere. Review, then drop those files from the
#    affected snapshots and check again.
sudo ./scripts/restic-repo-repair.sh "${job}" repair-snapshots-dry-run
sudo ./scripts/restic-repo-repair.sh "${job}" repair-snapshots
sudo ./scripts/restic-repo-repair.sh "${job}" prune
sudo ./scripts/restic-repo-repair.sh "${job}" check

sudo systemctl start "restic-backup@${job}.timer"
```

`repair-packs` does not restore anything from the source data by itself. It
removes the damaged pack from the index and keeps what was still readable; the
missing blobs come back with `backup-force`, as far as the source files still
have the same content. Any other restic command can be run against the job's
repository with `restic-repo-repair.sh <job> restic <args>`, for example
`restic unlock` after an interrupted run.

## Data source policy

The stack intentionally backs up each source through its own job instead of a
broad `/srv/backup/zeus` snapshot. This avoids overlapping snapshots for
`ecodms`, `paperless-ngx`, `n8n` and `portainer` and keeps retention, tags and
repository paths independent per backup source.

Each job declares the host paths that should be mounted into the Restic container
with `RESTIC_CONTAINER_BACKUP_SOURCE_1`, `RESTIC_CONTAINER_BACKUP_SOURCE_2` and
`RESTIC_CONTAINER_BACKUP_SOURCE_3`. The names are intentionally container-scoped:
Compose mounts them as `/source/1`, `/source/2` and `/source/3`, and the job's
`BACKUP_PATHS` selects the directories or files to include.

Database dumps should be written uncompressed where practical, then atomically
renamed from a temporary file to their final filename. Restic can then deduplicate
stable SQL dumps more effectively.

Jobs can define `PRE_BACKUP_COMMAND` and `POST_BACKUP_COMMAND` in `jobs/<name>.env`.
The systemd service runs a host-side orchestrator that executes the pre-backup
command, then the Restic container, then the post-backup command. The post-backup
command is also attempted when the pre-backup command or Restic fails, so stopped
applications can be started again.

Hook commands that call a script from this repository must address it through
`${REPO_DIR}`, which the orchestrator exports as the absolute path of the stack
checkout:

```sh
PRE_BACKUP_COMMAND='"${REPO_DIR}/scripts/restic-fhem-pre-backup.sh"'
```

A relative `./scripts/...` path does not work. The systemd service runs with `/`
as its working directory, so such a hook fails with status 127 and the job skips
its Restic phase entirely.

`POST_BACKUP_COMMAND` is the exception: keep it inline, as `bitwarden`,
`paperless` and `authelia` do. If a redeploy replaces the stack directory while
the job runs, the orchestrator falls back to running the post-backup command
itself from the already sourced job file. That fallback works for an inline
command, but not for a script under `${REPO_DIR}`, which the redeploy removed
along with the helpers. Containers stopped by the pre-backup phase would then
stay down.

Generic systemd job flow:

```text
systemd on host
  -> scripts/systemd-backup-job.sh <job> on host
     -> scripts/notify-backup-job.sh <job> started on host
     -> scripts/pre-backup-job.sh <job> on host
        -> optional PRE_BACKUP_COMMAND from jobs/<job>.env
     -> docker compose run restic-job /scripts/restic-job.sh <job>
        -> scripts/restic-job.sh inside the Restic container
        -> restic backup --json writes /output/<job>-backup.jsonl
     -> scripts/post-backup-job.sh <job> on host
        -> optional POST_BACKUP_COMMAND from jobs/<job>.env
     -> scripts/notify-backup-job.sh <job> success|failure on host
```

The orchestrator keeps Docker control, application stop/start commands and n8n
notifications on the host. Only the Restic repository operations run inside the
`restic-job` container.

The Paperless job stops the webserver container while leaving Postgres and helper services running,
creates `/srv/backup/zeus/paperless-ngx/db/latest.sql` with `pg_dump`, runs Restic,
and starts the webserver container again afterwards.

The Portainer job does not need a local Portainer stack file. Before Restic runs,
it calls Portainer's backup API and writes the archive atomically to
`/srv/backup/zeus/portainer/latest.tar.gz`; Restic backs up that generated file.
Portainer documents that this backup includes the Portainer database and stack
files deployed through Portainer, but not the managed containers, images,
volumes or application data. Create an administrator API key in Portainer and put
it into `/etc/docker-restic-config/secrets.env`:

```sh
PORTAINER_API_KEY=ptr_...
PORTAINER_BACKUP_PASSWORD=change-this-encryption-password
```

`PORTAINER_BACKUP_PASSWORD` is optional for the API request, but using it is
recommended because the generated archive contains sensitive Portainer
configuration and credentials.

The FHEM job starts at 00:16 and waits for today's completed
`LoggingDB.reduce2` run and the explicit `FHEM.Backup:pipeline_complete`
reading. A CSV export warning is logged but does not block the authoritative
PostgreSQL dump. The hook creates an uncompressed custom-format dump from
`postgres-fhem/fhem`, validates it with `pg_restore --list`, and atomically
publishes it as `/srv/backup/zeus/fhem/postgres/latest.dump`. A failed, empty,
or invalid dump aborts the job.

Restic backs up `/opt/docker/fhem/app` and the complete
`/srv/backup/zeus/fhem/postgres` directory. The latter contains `latest.dump`
and up to 14 daily DbRep CSV exports from `LoggingDB_PG`. PostgreSQL uses the
existing container role and local authentication; no database password is
copied into this repository. Internal dump compression is disabled so Restic
can compress and deduplicate the archive itself.

New MariaDB dumps are no longer created or included. Existing MariaDB backups
remain available in older Restic snapshots according to their retention period;
this change does not delete their local dump file or any existing snapshot.
See [`docs/fhem-postgresql-restore.md`](docs/fhem-postgresql-restore.md).

The n8n job creates its own PostgreSQL dump before Restic runs. The hook
`scripts/restic-n8n-pre-backup.sh` writes an uncompressed plain SQL dump of the
database in `n8n-postgres-1` (`pg_dump --no-owner --no-privileges`) to
`/srv/backup/zeus/n8n/db/latest.sql`. The dump is written to a temporary
file, checked for the `PostgreSQL database dump complete` trailer and then
published atomically with mode 0640; a failed, empty or truncated dump aborts
the job and leaves the previous `latest.sql` untouched. A stale `latest.sql`
from the old job is replaced by the first run. The hook also saves
`N8N_ENCRYPTION_KEY` from `/home/node/.n8n/config` in `n8n-n8n-1` to
`/srv/backup/zeus/n8n/meta/n8n_encryption_key.env` (mode 0600). Without that key
the credentials in the dump cannot be decrypted, so a missing key aborts the job
too; set `N8N_KEY_FILE=` (empty) to skip the key snapshot.

The dump contains workflows, credentials and execution data, and the key
decrypts those credentials. The hook therefore sets both the `db` and the `meta`
directory to mode 0750 (override with `N8N_PG_DUMP_DIR_MODE` and
`N8N_KEY_DIR_MODE`). Dump and key end up in the same Restic repository, so
whoever can open that repository gets both; keep the repository password and the
SFTP access to `tiffy` as protected as the n8n credentials themselves. Only one
hook run may use the temporary files at a time: the hook takes an exclusive
`flock` on `/run/lock/restic-n8n-pre-backup.lock` (`N8N_LOCK_FILE`) and a second
run exits with status 75. If the hook receives SIGHUP, SIGINT or SIGTERM it
removes its temporary files and exits.

The Restic container mounts only `/srv/backup/zeus/n8n` (`/source/1`) and backs
up `/source/1/db` and `/source/1/meta`, so the uncompressed dump can be
deduplicated between snapshots and Restic's retention replaces the separate
rotation. Because the path set differs from the old snapshots (`/source/1`),
the first run has no parent snapshot and rescans the files; chunks that already
exist in the repository are not uploaded again. The n8n data volume itself
(`/home/node/.n8n`) is not part of this job.

This job replaces the former host-side `n8n-docker-pg-backup.sh` systemd job and
its gzip files under `/srv/backup/zeus/n8n/backups`. After the first successful
Restic run, disable that systemd timer. Old Restic snapshots keep the `backups/`
content until their retention expires; the new job no longer backs up `backups/`.

The z2m job backs up the live Zigbee2MQTT data directory
`/opt/docker/fhem/zigbee2mqtt/data` without stopping the container. This includes
`configuration.yaml`, `coordinator_backup.json`, `database.db`, `state.json`,
device icons and logs. The Zigbee network key is covered by the backup because
it is stored in `configuration.yaml` and also present in the coordinator backup.

The ansible-docker job backs up the complete Ansible checkout
`/home/sven/git_repos/ansible-docker`, including its `.git` directory. The job
exists because that working copy holds files that are deliberately not committed
but are required to run Ansible: `.vault_pass`, the private key
`keys/ansible_ed25519`, and untracked host variables such as
`inventory/host_vars/pi3/main.yml`. Backing up the whole directory instead of
selected paths also covers files that become ignored or untracked later, and
keeps a copy of the repository history independent of the GitHub remote.

Restoring this job alone is not enough to regain access: the snapshot contains
the Ansible vault password and SSH key, but the repository itself is encrypted
with `RESTIC_PASSWORD` from `/etc/docker-restic-config/secrets.env`, which is
only backed up by the `etc` job under the same password. Keep an offline copy of
`RESTIC_PASSWORD` outside this host.

If `N8N_BACKUP_WEBHOOK_URL` is set, the orchestrator sends JSON `started`,
`success` and `failure` events to n8n. Notification delivery failures are logged
but do not change the backup result. The payload contains `source`, `event`,
`job`, `status`, `host`, `exitCode`, `timestamp`, `startedAt`, `finishedAt`,
`durationSeconds` and `restic`. The `restic` field is the raw Restic
`backup --json` summary object. The complete Restic JSONL output is also
written to `${RESTIC_OUTPUT_DIR:-/opt/docker/restic/output}/<job>-backup.jsonl`.

## Scheduling

Prefer host-level systemd timers from this repository. Every `jobs/*.env` file
with `SYSTEMD_ON_CALENDAR` is installed as a sibling `restic-backup@<job>.timer`
next to the Paperless timer. The timers prepare or require consistent
application dumps and then execute the relevant Restic one-shot job:

```sh
docker compose \
  --project-directory /opt/docker/portainer-compose-unpacker/stacks/restic/docker-restic-config \
  -f /opt/docker/portainer-compose-unpacker/stacks/restic/docker-restic-config/docker-compose.yml \
  run --rm restic-job /scripts/restic-job.sh paperless
```

This keeps database credentials in the application stacks while Restic only
needs filesystem access to the dump directories.
