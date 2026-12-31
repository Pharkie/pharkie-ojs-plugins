# Upgrading OJS

OJS runs from PKP's official image, `pkpofficial/ojs`, pinned by tag and digest
in [`docker/ojs/Dockerfile`](../docker/ojs/Dockerfile). An upgrade is four
steps: change that line, build, recreate the container, upgrade the database.
This page says how the new code reaches the server, what is kept, and how to
run and undo an upgrade on a live box.

## How the code reaches the volume

`/var/www/html` is the named volume `ojs_data`. Docker copies an image's files
into a named volume only when the volume is first created, so a new
image tag would have left the old OJS running: the image changed and the code
did not.

The image now keeps its patched code a second time, in `/opt/ojs-code`, with an
id in `/opt/ojs-code.id` (a hash of every file). At each start the entrypoint
compares that id with the one the volume last received
(`/var/www/html/.ojs-code-id`). When they differ it copies the code in with
`rsync --delete`, empties `cache/`, and records the new id. A restart on the
same image does nothing.

The sync leaves alone:

| Kept | Why |
|---|---|
| `config.inc.php` | Templated from `.env` on every start anyway |
| `cache/` | Emptied after a sync, never copied |
| `public/` | Uploaded journal and site images, stylesheets, profile pictures |
| Anything mounted below `/var/www/html` | The bind-mounted plugins and API handlers. Read from `/proc/self/mountinfo`, so a new mount is covered without a change here |
| Top-level entries the image does not ship | A site verification file, a hand-made `.htaccess` |
| Plugin folders the image does not ship | A plugin installed through the Plugin Gallery or by hand, such as `crossrefReferenceLinking` |

Kept names are matched literally, so a name holding `[`, `*` or `?` is kept
too. `docker/ojs/tests/code-sync.test.sh` runs the entrypoint's sync, with the
image's rsync, against throwaway folders (`OJS_IMAGE=<image>` to pick the
image); run it after changing the sync.

Everything else in the tree is the image's. **A core file edited by hand on the
server is replaced at the next new image.** A change to OJS's own code belongs
in [`docker/ojs/patches/`](../docker/ojs/patches/) (see ARCHITECTURE.md, "OJS
core patches"). Each patch exits non-zero when its target has moved, so a
release that breaks one fails the build, never the server.

## The database gate

New code over an old database must not serve pages or run scheduled tasks. So
when the database's OJS version (`versions` table) differs from the code's
(`dbscripts/xml/version.xml`), the entrypoint holds: Apache and cron do not
start, and the log says what to run. It starts them, after emptying `cache/`,
as soon as the versions match. The same gate stops old code running over a
newer database after a half-done rollback.

The entrypoint never starts without the database. It waits two minutes for
it, then exits, and Docker's restart policy starts it again. Whether OJS is
installed is read from the database's tables, so a database it cannot reach
is never taken for an empty one (which would run the installer).

The upgrade itself is never run by the entrypoint. `tools/upgrade.php` changes
the database for good and is not one transaction: a run that fails part-way is
restored from the backup taken just before it, never retried. A container that
retried it on every restart would do exactly the wrong thing. So it is run by
hand, once, after the backups:

```bash
docker compose -f docker-compose.yml -f docker-compose.staging.yml exec -u www-data ojs \
  php -d memory_limit=2048M tools/upgrade.php upgrade
```

The journal's container is limited to 1536 MB plus 256 MB of swap
(`docker-compose.yml`). The upgrade shares that, with Apache held while the
database and code differ. If a job is killed for memory, raise the limit for
that job and put it back afterwards:

```bash
ID=$(docker compose -f docker-compose.yml -f docker-compose.staging.yml ps -q ojs)
docker update --memory 2560m --memory-swap 2816m "$ID"
# ... run the job ...
docker update --memory 1536m --memory-swap 1792m "$ID"
```

As `www-data`, so the files it writes stay writable by Apache.

## Upgrading to a new release

1. **Read the release notes** in the new image,
   `docs/release-notes/README-3.5.0` (or the next series), for config changes,
   and diff `config.TEMPLATE.inc.php` against
   [`docker/ojs/config.inc.php.tmpl`](../docker/ojs/config.inc.php.tmpl).
2. **Pin the new image** in the Dockerfile's `FROM`, tag and digest:
   ```bash
   docker pull --platform linux/amd64 pkpofficial/ojs:<tag>
   docker image inspect --format '{{index .RepoDigests 0}}' pkpofficial/ojs:<tag>
   ```
3. **Build.** A patch that no longer applies, or PHP older than 8.3.36
   (PHP2Shell), fails the build.
4. **Rehearse locally** on a checkout of what the server runs now: bring it up
   on the old image, then check out the new commit and follow the server steps
   below against it.
5. **On the server**: the steps below.

## On the server

Not with `scripts/infra/deploy.sh`: its setup step would meet OJS held at the
gate. Run PHP in the container as `www-data` (`exec -u www-data`), never as
root, so the cache files it writes stay writable by Apache.

The upgrade from 3.5.0-3 to 3.5.0-7 on the server took:

| Step | Time |
|---|---|
| Build, while the old container serves (base image already pulled) | 65 s |
| Stop | 4 s |
| Database dump (97 MB gzipped) and code volume tar (146 MB) | about 25 s |
| Start: code sync to the hold (12,186 files created, 11,256 deleted) | 13 s |
| `upgrade.php upgrade` | 1 s |
| **Stop to serving** | **about 90 s** |

In `/opt/pharkie-ojs-plugins`, with these set in the shell first:

```bash
DC="docker compose -f docker-compose.yml -f docker-compose.staging.yml"
CID=$($DC ps -aq ojs)
IMG=$(docker inspect --format '{{.Config.Image}}' "$CID")
VOL=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/www/html"}}{{.Name}}{{end}}{{end}}' "$CID")
OLD=$(git rev-parse HEAD)
BK=/opt/backups/ojs/upgrade-$(date +%Y%m%d-%H%M%S)
echo "$IMG | $VOL | $OLD | $BK"
```

1. **Look first**, while OJS serves:
   - `$DC exec -T -u www-data ojs php tools/upgrade.php check`: the code and
     database versions, which should match.
   - `grep -c '^OJS_APP_KEY=.' .env` prints 1 (never print the key). Without
     it every start writes a new key, and everyone is signed out.
   - `df -h / /var/lib/docker`: room for the new image (about 3 GB) and the
     backups.
   - `git fetch && git diff --stat HEAD <commit> -- plugins/ api/`: plugin
     code changes arrive with the checkout and are served at once, because
     they are bind-mounted.
2. **Tag the running image for rollback**, by the ID the container runs, so
   it is the old image even after a build:
   `docker tag "$(docker inspect --format '{{.Image}}' "$CID")" "$IMG:rollback"`.
3. **Check out, take the inventory, and build** while the old container
   still serves: `git checkout <commit>`, then
   `scripts/ojs/volume-inventory.sh`, then `$DC build ojs`. The inventory
   lists what the sync will replace, delete and keep. A replaced or deleted
   file you did not expect is a hand change on the server: make it a patch,
   or let it go. The tar in step 5 keeps it either way.
4. **Pause the URL monitors** from a workstation:
   `bash ../membership-platform/scripts/monitoring/maintenance-window.sh --pause`.
5. **Stop OJS and back up.** The journal is down from here.
   ```bash
   $DC stop ojs
   mkdir -m 700 "$BK" \
     && ( set -o pipefail; $DC exec -T ojs-db sh -c 'exec mariadb-dump --single-transaction --routines --triggers -uroot -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' | gzip > "$BK/ojs-db.sql.gz" ) \
     && docker run --rm --entrypoint tar -v "$VOL":/v:ro -v "$BK":/b "$IMG:rollback" czf /b/ojs_data.tgz -C /v . \
     && gzip -t "$BK/ojs-db.sql.gz" && gzip -dc "$BK/ojs-db.sql.gz" | tail -1 | grep -q 'Dump completed' \
     && gzip -t "$BK/ojs_data.tgz" && echo "both backups readable"
   ```
   Go on only if it prints "both backups readable". Each step runs only if
   the one before it worked: `mkdir` refuses a `$BK` that already exists, so
   a second run never writes over the first run's backups; the dump fails if
   `mariadb-dump` does, not only if `gzip` does; and a dump that stopped
   early has no "Dump completed" line at its end. If it does not print, `$DC
   start ojs` brings the old journal back while you find out why; to try
   again, set `BK` afresh (`BK=/opt/backups/ojs/upgrade-$(date
   +%Y%m%d-%H%M%S)`).
6. **Recreate**: `$DC up -d ojs`, then `$DC logs -f ojs` until it says
   "Holding Apache and cron". The sync lines come first.
7. **Upgrade the database**: `$DC exec -T -u www-data ojs php tools/upgrade.php
   check`, then the upgrade command above. Within five seconds of
   "Successfully upgraded" the log says "Database is OJS ... Starting." and
   the journal serves.
8. **Check** the journal: `$DC exec -T -u www-data ojs php tools/upgrade.php
   check` (both versions new), home page, archive, an article and its PDF, the
   stylesheet, sign-in, the wpojs API (`$DC exec -T ojs curl -s
   http://localhost/index.php/<journal>/api/v1/wpojs/ping`), and no `PHP
   Fatal` in `$DC logs ojs`. Then `scripts/monitoring/content-check.sh
   --host=<host>` and `bash ../membership-platform/scripts/monitoring/maintenance-window.sh --resume`.
9. **Later**, once the journal has run a few days without trouble:
   `rm -r "$BK"` and `docker image rm "$IMG:rollback"`.

## Rolling back

Code and database go back together, never one alone. With `DC`, `IMG`,
`VOL`, `OLD` and `BK` as they were set above, first prove both backups read
back to their end, because the next commands empty the volume:

```bash
gzip -t "$BK/ojs-db.sql.gz" && gzip -dc "$BK/ojs-db.sql.gz" | tail -1 | grep -q 'Dump completed' \
  && gzip -t "$BK/ojs_data.tgz" && echo "both backups readable"
```

Only if that prints "both backups readable":

```bash
$DC stop ojs \
  && docker run --rm --entrypoint sh -v "$VOL":/v -v "$BK":/b:ro "$IMG:rollback" -c 'tar tzf /b/ojs_data.tgz >/dev/null && find /v -mindepth 1 -delete && tar xzf /b/ojs_data.tgz -C /v' \
  && ( set -o pipefail; gunzip -c "$BK/ojs-db.sql.gz" | $DC exec -T ojs-db sh -c 'exec mariadb -uroot -p"$MYSQL_ROOT_PASSWORD" "$MYSQL_DATABASE"' ) \
  && git checkout "$OLD" \
  && docker tag "$IMG:rollback" "$IMG:latest" \
  && $DC up -d --no-build --force-recreate ojs \
  && echo "rolled back"
$DC exec -T -u www-data ojs php tools/upgrade.php check | grep version:     # both the old version
```

Each step runs only if the one before it worked, so code and database go
back together or OJS stays stopped. If it stops short of "rolled back", fix
what failed and run the same block again: every step in it can be repeated.

The dump drops and recreates every table it holds. A table a release adds
would stay behind, unused by the old code. The restored volume holds the old
code with its own code id (or none), and the database the old version, so
nothing syncs, the gate passes, and the old image starts as it did before.

## Changing the database passwords

The OJS database's passwords live in four places: the MariaDB accounts
themselves, `.env`, the `ojs` container's environment (templated into
`config.inc.php` at start), and the `ojs-db` container's environment. MariaDB
reads `MYSQL_PASSWORD` and `MYSQL_ROOT_PASSWORD` only when it first creates
its data, so changing `.env` changes no account, and a running container
keeps the values it was started with.

1. Change the account in MariaDB (`ALTER USER`), as root.
2. Put the same value in `.env` (`OJS_DB_PASSWORD`, or
   `OJS_DB_ROOT_PASSWORD` for root).
3. Recreate **both** containers: `$DC up -d --force-recreate ojs-db ojs`.

Skip `ojs-db` in step 3 and the journal works, but everything that reads the
password from that container's environment fails: the monitors
(`mariadb -p$MYSQL_PASSWORD`), and the backup and rollback commands above
(`$MYSQL_ROOT_PASSWORD`).
