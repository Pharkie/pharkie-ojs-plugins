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

The upgrade itself is never run by the entrypoint. `tools/upgrade.php` changes
the database for good and is not one transaction: a run that fails part-way is
restored from the backup taken just before it, never retried. A container that
retried it on every restart would do exactly the wrong thing. So it is run by
hand, once, after the backups:

```bash
docker compose -f docker-compose.yml -f docker-compose.staging.yml exec -u www-data ojs \
  php -d memory_limit=2048M tools/upgrade.php upgrade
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

Run in `/opt/pharkie-ojs-plugins`, with
`DC="docker compose -f docker-compose.yml -f docker-compose.staging.yml"`.

1. **Before.** Pause the URL monitors
   (`scripts/monitoring/maintenance-window.sh --pause`, from a workstation).
   Note the running versions: `$DC exec ojs grep release dbscripts/xml/version.xml`
   and the `versions` row for `ojs2`. Check `OJS_APP_KEY` is set in `.env`
   (its presence, never its value): without it every start writes a new key.
2. **Tag the running image for rollback**, before the build replaces its name:
   `docker tag pharkie-ojs-plugins-ojs:latest pharkie-ojs-plugins-ojs:rollback`,
   and note `git rev-parse HEAD`.
3. **Update the checkout and build** while the old container still serves:
   `git fetch && git checkout <commit>`, then `$DC build ojs`.
4. **Stop OJS and back up**: `$DC stop ojs`, then a database dump and a tar of
   the `ojs_data` volume (commands in the PR or runbook for the upgrade).
5. **Recreate**: `$DC up -d ojs`. The log shows the code sync, then the gate
   holding.
6. **Upgrade the database** with the command above. The gate starts Apache
   within five seconds of it finishing.
7. **Check** the journal (home page, archive, an article and its PDF, sign-in,
   the stylesheet, the wpojs API), then `scripts/monitoring/content-check.sh
   --host=<host>` and resume the monitors.

## Rolling back

Code and database go back together; neither alone.

1. `$DC stop ojs`
2. Restore the `ojs_data` volume from its tar (empty it first).
3. Restore the database from the dump.
4. `git checkout <the noted commit>`,
   `docker tag pharkie-ojs-plugins-ojs:rollback pharkie-ojs-plugins-ojs:latest`,
   `$DC up -d --no-build --force-recreate ojs`.

The restored volume holds the old code and the old image's id, and the
restored database the old version, so nothing syncs and the gate passes.
