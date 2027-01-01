# Changelog

All notable changes to this project will be documented in this file.

Format follows [Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

The journal's files backup now holds `/var/www/html/public` (uploaded images, covers, site styles) as well as `/var/www/files`, in the same tarball under `public/`. Restoring it takes two commands: `docs/setup-guide.md`, "Restoring the files".

- **A full journal queue turns people away at once.** In a burst of more than 48 connections Linux switched to SYN cookies, and a connection that then found Apache's queue full was neither queued nor refused: it waited, sometimes past 90 seconds, and was let in when a worker freed. `net.ipv4.tcp_syncookies=0` in the journal container (`docker-compose.yml`) makes those get Caddy's 502 in about 3 seconds like the rest. It was why the flood test failed about one run in three.
- **Scheduled tasks run as `www-data`.** Run by root, they left folders under `cache/` and `files_dir` that Apache could not write, so queued usage-statistics jobs failed. At start the entrypoint hands what root left in `usageStats/` and `scheduledTaskLogs/` back to `www-data`.

### Removed

- **Adminer.** The database GUI is gone from `docker-compose.yml`, the local and staging overrides, the devcontainer's port forwards, the e2e tests, `smoke-test.sh` and the hourly `monitor-safe.sh`; nobody used it, and it was one more service listening on the box. Use the MariaDB client in the database container instead: `docker compose exec ojs-db mariadb -u ojs -p ojs` (`docs/support-runbook.md`, "Database access").

### Fixed

- **Scheduled tasks run once.** OJS 3.5 also runs them at the end of web requests unless `[schedule] task_runner` is off, and it does not record the cron's runs, so daily and monthly tasks could run twice. The template turns it off; the container's hourly cron is the only runner. There is no catch-up: a container that is down at 00:00 (journal time) misses that day's tasks. The subscription expiry reminder could only be sent by the web runner (from cron it threw before sending anything), so a core patch (`subscription-reminder-from-cron.php`) goes with it. Test: `docker/ojs/tests/schedule-once.test.sh`.

### Security

- **Sync API hardening.** Password, email and delete requests for any user who holds any role other than reader, author or reviewer (in any context, ended roles included) are refused with 403 and change nothing; the WordPress sync only ever touches readers, authors and reviewers. A new `[wpojs] trusted_proxies` setting (addresses, CIDRs or `private`) makes the IP allowlist judge the real caller behind a reverse proxy: the last `X-Forwarded-For` hop that is not a trusted proxy, believed only when the TCP peer is one; unset, behaviour is unchanged. `allowed_ips` also takes IPv6 CIDR now.
- **OJS 3.5.0-7 LTS, which fixes CVE-2025-67891.** OJS before 3.5.0-6 pasted the request's host into the LESS source of its stylesheet unescaped, so a forged `Host` or `X-Forwarded-Host` could inject LESS; 3.5.0-6 escapes it (pkp/pkp-lib#13571). `allowed_hosts` and the `X-Forwarded-Host` Caddy sets stay as a second line of defence. The image ships PHP 8.3.37, so the patched-PHP stage for PHP2Shell is gone, and the build fails if PHP is ever older than 8.3.36. **A new image now reaches the server**: `/var/www/html` is a named volume, filled from the image only when it was created, so until now a new tag changed nothing. The image keeps its code a second time and the entrypoint copies it into the volume when it changes, keeping uploads, config, bind mounts and plugins installed by hand; it then holds Apache and cron until `tools/upgrade.php` has brought the database to the code's version. Core patches now fail the build when their target has moved, never silently. How to run, check and undo an upgrade: `docs/ojs-upgrade.md`; `scripts/ojs/volume-inventory.sh` lists what a sync will replace.
- **The journal behind Cloudflare's proxy.** `ojs.caddy` renews the journal's certificate by HTTP-01 alone, since TLS-ALPN-01 cannot reach Caddy through Cloudflare; writes an access log, `/var/log/caddy/ojs-access.log`, kept 90 days, with reset, activation, invitation, reviewer, ORCID, API and Stripe tokens, members' email lookups and session cookies redacted; and hands OJS `{client_ip}` as `X-Forwarded-For`, so OJS gets the visitor's address once the shared Caddy trusts Cloudflare's ranges, and a value no client can write. `expose_php = Off` for the journal and the WordPress rig: no `X-Powered-By: PHP/8.3.36`.
- **PHP2Shell (CVE-2026-109618, CVE-2026-109619): the journal and the WordPress rig move to patched PHP.** Both bugs give unauthenticated remote code execution from an ordinary multipart form upload, worst under Apache mod_php, which both containers run. OJS goes from PHP 8.3.29 to 8.3.36: PKP has published no patched `pkpofficial/ojs` image, so `docker/ojs/Dockerfile` builds the same extensions PKP's image carries on the official `php:8.3.36-apache-trixie` image, with PKP's own installer, and lays that PHP over PKP's. OJS 3.5.0-3, its code volume and its config are unchanged, and `php-overrides.ini` still applies at the same path. The WordPress rig goes from 8.2.30 to 8.2.35, its base pinned to the patch tag. Both also turn off `session.upload_progress.enabled`, the advisory's mitigation, which neither app uses.

### Changed

- **The box runs the journal without the WordPress rig.** In `docker-compose.staging.yml`, `wp` and `wp-db` are behind the `wp-rig` profile, so a plain `docker compose up -d` on a server leaves them off; local dev is unchanged. Adminer no longer needs `wp-db` and opens on `ojs-db`. The monitors need no WordPress: `monitor-safe.sh` checks preflight and subscription types from inside the `ojs` container and drops the rig's checks, and `monitor-deep.sh` replaces the rig's sync round-trip, reconcile and fence with read-only checks of the sync API (a keyed lookup of an address that cannot exist, refusal without a key and with a wrong one, and the server errors in the API's request log). `setup.sh` sets up the journal alone when the rig is off, and `deploy.sh` snapshots `wp-db` only when it runs, and writes each snapshot 600 from the start.

### Features

- **Fence: an install can be limited to writing only test accounts on OJS** (`WPOJS_FENCE_EMAIL_PATTERN`). The WordPress test rig's sync talks to the live journal and holds a March copy of 684 real members linked to their live journal accounts; the daily deep monitor reconciles all of them, so a lapse or edit on the rig could have changed a real member's journal access. The rig is now fenced to `@test.invalid` addresses: reads and the monitor's own round-trip are unaffected, every other write is refused in the API client before a request is made, and `wp ojs-sync fence` proves it (run daily by the deep monitor). Unfenced installs behave exactly as before. See `docs/wpojs-sync-plugin.md#fence`.

### Bug fixes

- **OJS start-up, after a review of the code sync.** A database OJS cannot reach at start no longer counts as an empty one: the entrypoint waits two minutes (each attempt capped at 5 s), logs the last connection error, then exits for Docker to restart it, where before it started Apache with `installed = Off` and ran the installer. It installs only into a database with no tables at all, and exits on one that has tables but no `journals` table. Kept names in the code sync are matched literally, so a hand-installed file or plugin whose name holds `[`, `*` or `?` is kept, not deleted (`docker/ojs/tests/code-sync.test.sh`). The start-up log no longer prints the cron heartbeat URL. A dangling top-level symlink is kept like any other entry the image does not ship. `docs/ojs-upgrade.md` proves the database dump complete (its own end line, and `mariadb-dump`'s exit status, not only `gzip`'s) and both backups readable before going on or before a rollback empties anything, never writes over an earlier run's backups, chains the rollback so code and database go back together or not at all, runs PHP as `www-data` throughout, carries the server's timings, and says how to change the database passwords.
- **Members who never buy anything could not reach the journal.** Access was resolved from WooCommerce Subscriptions and WP roles only, so the six life members — an active `LIFE MEMBER` plan, no end date, no subscription, and no role saying so (WC Memberships' Role Handler add-on is off on live) — had no OJS account at all. Eight active members were affected. The resolver now has a third path, WooCommerce Memberships plans, with its own lifecycle hooks; a plan with no end date produces a non-expiring OJS subscription. New setting: Settings → OJS Sync → *Access Without a Purchase* → Membership Plans (`wpojs_member_plans`); a plan grants nothing until it is ticked.
- Unticking the last WordPress role in the settings no longer silently keeps the old value (checkbox groups submit nothing when empty).
- **Reconciliation re-expired the same lapsed members every day, for ever.** `_wpojs_user_id` stays on a WP user after they lapse, so the stale-access check kept re-detecting them and re-expiring an already-expired OJS subscription — 25 no-op calls a day on live, 713 in a month, burying the real expiries in the log. It now asks OJS whether the person still has access before queueing an expire, the same way the missing-access half already does. The rule is shared between the cron and the CLI (`WPOJS_Sync::filter_active_on_ojs`) so the two reconciliations can't disagree, and it fails open on an API error.

## [v1.3.0](https://github.com/Pharkie/wp-ojs-sync/releases/tag/v1.3.0) — 2026-03-08

### Features

- Password hash sync — bulk sync and ongoing password changes push WP hashes to OJS; members log in with existing WP credentials (no separate "set your password" step)
- `--bulk` flag required for bulk sync (prevents accidental full syncs)
- Load-based backpressure replaces count-based rate limiting
- `scripts/infra/generate-env.sh` — random credential generation for all environments
- Deployment tooling: `init-vps.sh`, `deploy.sh`, `smoke-test.sh`, `load-test.sh`
- Concurrent Playwright run protection (lockfile guard)

### Bug fixes

- Bulk sync not sending password hash (4th arg ignored)
- HPOS compatibility fix
- Deploy script env var validation

### Security

- All hardcoded dev passwords eliminated — Docker Compose fails fast if secrets unset
- `scripts/infra/generate-env.sh` generates random credentials for every environment

### Docs

- Plugin reference split into 3 docs (WP-CLI, WP admin, plugin reference)
- OJS API reference split from internals
- README restructured with mermaid architecture diagram
- Staging/prod setup, email setup, hosting benchmark docs

### 58 E2E tests passing

## [v1.2.5](https://github.com/Pharkie/wp-ojs-sync/releases/tag/v1.2.5) — 2026-03-04

- Admin page smoke tests
- Fix `init-vps.sh` SSH wait loop
- Fix `.env` permissions in deploy script

## [v1.2.0](https://github.com/Pharkie/wp-ojs-sync/releases/tag/v1.2.0) — 2026-03-04

### Settings page overhaul

- WP admin settings page restructured for clarity
- OJS subscription type fields now populated via dropdowns from the OJS API
- Connection status shown automatically on page load (replaces manual Test Connection button)

### OJS plugin: subscription-types API

- New `GET /wpojs/subscription-types` endpoint — returns type IDs with human-readable names

### Dev environment

- UM roles registered with display names matching production
- Script renamed: `seed-subscriptions.php` → `setup-and-sample-data.php`
- Journal name "Existential Analysis" configured automatically with `--with-sample-data`

### Bug fixes

- OJS UI message corruption — moved plugin settings from `config.inc.php` to `plugin_settings` DB table
- E2E test cleanup — fixed GDPR-anonymised user cleanup, suppressed textdomain notice

### 35 E2E tests passing

## [v1.1.1](https://github.com/Pharkie/wp-ojs-sync/releases/tag/v1.1.1) — 2026-03-03

First release validated on staging with real member data.

### Bug fixes

- `hash_equals()` TypeError on numeric secrets — PHP INI parser returns int for numeric-only config values; now cast to `(string)`
- `checkRateLimit()` crash when `wpojs_api_log` table missing — wrapped in try/catch
- `getInstallSchemaFile()` is `final` in OJS 3.5 — replaced with `getInstallMigration()` using Laravel Migration class
- Preflight didn't check for API log table or subscription types — added both checks
- CLI `sync` rejects unknown flags — `--user=` now errors instead of silently running a full bulk sync
- `--user=` → `--member=` corrected in all docs

### New

- Non-Docker deployment guide (`docs/non-docker-setup.md`)
- Launch sequence updated with explicit subscription type setup steps

### 35 E2E tests passing
