# Docker Setup Guide

> **The WordPress in this stack is a test rig.** It exists to exercise the
> WP↔OJS integration before a change reaches the live site, and will never be
> promoted to be the real site — Harbour replaces WordPress (decided
> 2026-07-29). It is kept because the integration is still in production until
> Harbour cut-over. **Live WordPress is on Krystal, not here.** It runs in local
> dev only: on a server (`docker-compose.staging.yml`) it is behind the `wp-rig`
> profile and off unless `COMPOSE_PROFILES=wp-rig` is set.

> **The WordPress container is not given `.env`.** Bedrock's config reads its
> 17 variables from the container environment instead (`environment:` in the
> `wp` service, the same pattern the OJS service uses). Mounting the file would
> put all 82 of this project's secrets — the OJS admin and DB-root passwords
> among them — inside a public-facing web container to supply those 17.
> Note `application.php` guards with `file_exists`, not `is_readable`, so an
> *unreadable* `.env` is worse than none: it enters the branch and phpdotenv
> throws, taking out wp-admin with a stack trace. Don't leave an empty
> `wordpress/.env` placeholder lying around — that is exactly what happened
> (fixed 2026-07-29).

`docker-compose.yml` (in the project root) runs four containers — WordPress + MariaDB, OJS + MariaDB — on a shared network so WP can call OJS endpoints directly. Setup scripts (`scripts/wp/setup-wp.sh`, `scripts/ojs/setup-ojs.sh`) run after containers start to create the journal, configure subscriptions, activate plugins, and optionally import sample data. Both plugins are bind-mounted from `plugins/` so edits are reflected immediately. All config comes from `.env`.

The same stack works locally, on staging, and in production — only the `.env` and compose overrides differ.

For deploying to a VPS, see [VPS deployment](vps-deployment.md). For installing plugins without Docker, see [non-Docker setup](non-docker-setup.md).

## Getting started

```bash
# 1. Build and start
docker compose up -d --build

# 2. Wait for OJS auto-install (check logs)
docker compose logs -f ojs

# 3. Run setup scripts (--with-sample-data imports test users + articles)
docker compose exec wp bash /var/www/html/scripts/wp/setup-wp.sh --with-sample-data
docker compose exec ojs bash /scripts/ojs/setup-ojs.sh --with-sample-data
```

## URLs

| Service | Browser URL | Internal (container-to-container) |
|---------|------------|-----------------------------------|
| WordPress | http://localhost:8080 | http://wp:80 |
| WP admin | http://localhost:8080/wp/wp-admin/ | — |
| OJS | http://localhost:8081 | http://ojs:80 |
| OJS journal | http://localhost:8081/index.php/ea | http://ojs:80/index.php/ea |
| OJS API (from WP) | — | http://ojs:80/index.php/ea/api/v1/wpojs/... |

There is no database GUI. Use the MariaDB client in the database container: `docker compose exec ojs-db mariadb -u ojs -p ojs` (or `wp-db`, user and database `wordpress`). See credentials below.

## Credentials

> **All passwords are randomly generated** — there are no default passwords. Run `scripts/infra/generate-env.sh` to create your `.env`, or let `rebuild-dev.sh` / `setup.sh --env=dev` do it automatically. Check your `.env` file for the actual values.

| | WordPress | OJS |
|--|-----------|-----|
| Admin user | `admin` / check `.env` `WP_ADMIN_PASSWORD` | `admin` / check `.env` `OJS_ADMIN_PASSWORD` |
| DB host | `wp-db` | `ojs-db` |
| DB name | `wordpress` | `ojs` |
| DB user | `wordpress` | `ojs` |
| DB password | check `.env` `DB_PASSWORD` | check `.env` `OJS_DB_PASSWORD` |
| Root password | check `.env` `WP_DB_ROOT_PASSWORD` | check `.env` `OJS_DB_ROOT_PASSWORD` |

API key for WP → OJS sync: check `.env` `WPOJS_API_KEY`.

## Commands

```bash
# Start
docker compose up -d

# Start + rebuild images
docker compose up -d --build

# Stop
docker compose down

# Stop and delete all data (full fresh start)
docker compose down -v

# Reset OJS only (wipes DB + volumes, reinstalls automatically)
./scripts/ojs/reset-ojs.sh

# Run WP setup (install core, activate plugins, set options)
docker compose exec wp bash /var/www/html/scripts/wp/setup-wp.sh
# ...with ~1400 anonymised test users + WCS subscriptions:
docker compose exec wp bash /var/www/html/scripts/wp/setup-wp.sh --with-sample-data

# Run OJS setup (create journal, subscription type, enable plugin, enable paywall)
docker compose exec ojs bash /scripts/ojs/setup-ojs.sh
# ...with 2 issues + 43 articles from live (issues set to require subscription):
docker compose exec ojs bash /scripts/ojs/setup-ojs.sh --with-sample-data

# View logs
docker compose logs -f        # all
docker compose logs -f ojs    # one service

# Shell into a container
docker compose exec wp bash
docker compose exec ojs bash

# Test WP → OJS connectivity
docker compose exec wp curl http://ojs:80/index.php/ea/api/v1/wpojs/ping
```

## Sample data (`--with-sample-data`)

The `--with-sample-data` flag on `setup-wp.sh` runs a three-step pipeline that populates the dev environment with realistic membership data from the live site:

| Step | Script | What it does | Speed |
|------|--------|-------------|-------|
| 1. Import users | `wp user import-csv` | Imports ~1,400 anonymised users from `docker/data/test-users.csv` as `subscriber` | ~2 min |
| 2. Apply roles | `scripts/wp/apply-roles.php` | Reads `original_role` column from CSV, updates `wp_usermeta` directly (UM roles can't be assigned via `wp user import-csv`) | ~2s |
| 3. Seed sample data | `scripts/wp/setup-and-sample-data.php` | Creates 6 WC subscription products, batch-inserts WCS subscription records for ~683 members with `um_custom_role_1–6`, and configures wpojs_* plugin options (type mapping, member roles, journal name) | ~1.5s |

Step 3 inserts the minimum rows needed for `wcs_get_subscriptions()` to find active subscriptions: `wp_posts` (subscription post), `wp_postmeta` (dates + customer), `wp_woocommerce_order_items` (line item), and `wp_woocommerce_order_itemmeta` (product ID). It also configures the `wpojs_*` plugin options (type mapping, member roles, manual roles, journal name).

**Result:** `wp ojs-sync status` shows ~684 active members (683 WCS + 1 manual role). The environment is ready for `wp ojs-sync sync --bulk`.

All three steps are idempotent — running `setup-wp.sh --with-sample-data` again skips already-imported data.

> **When in doubt, reset.** OJS stores state in three places (database, code volume, config file). If any one is stale, things break in confusing ways. This script handles all three.

## Resetting OJS

If OJS gets into a broken state (failed install, version change, corrupt DB), run:

```bash
./scripts/ojs/reset-ojs.sh
```

This handles everything in one shot:
1. Stops containers
2. Deletes the `ojs_data` volume (code) and `ojs_files` volume
3. Resets the OJS database
4. Starts containers — entrypoint generates config + auto-installs
5. Run `setup-ojs.sh` to create journal + subscription type

**Why all three steps matter:** OJS has state in three places — the database, the code volume (`ojs_data`), and `config.inc.php` (inside `ojs_data`). If any one of these is stale, the install will fail. The reset script handles all three.

**Changing OJS image version:** see [Upgrading OJS](ojs-upgrade.md). Docker does not update a named volume when the image changes, so the entrypoint copies the image's code into `ojs_data` itself, keeping `public/`, the config and the mounted plugins, and then holds Apache until `tools/upgrade.php upgrade` has brought the database to the same version. No reset needed.

## Architecture

| Service | Image / Build | App version | Notes |
|---------|---------------|-------------|-------|
| WordPress | Custom `docker/wp/Dockerfile` (from `php:8.2.35-apache-trixie`) | WP 6.9.1 (Bedrock), PHP 8.2.35 | Composer-managed deps. Base pinned to the patch release so a rebuild cannot reuse a cached older PHP |
| OJS | Custom `docker/ojs/Dockerfile` (from `pkpofficial/ojs:3_5_0-7`, pinned by digest) | OJS 3.5.0.7 LTS, PHP 8.3.37 | Adds envsubst, the mariadb client and rsync; applies the core patches; keeps a copy of the code for the volume sync ([Upgrading OJS](ojs-upgrade.md)). The build refuses PHP older than 8.3.36 (PHP2Shell) |
| MariaDB (both) | `mariadb:10.11` | 10.11 | — |

Do not use Docker tag `3_5_0-2` — it has a [known install bug](https://github.com/pkp/pkp-lib/issues/12144).

### WP: Bedrock layout

WordPress uses [Bedrock](https://roots.io/bedrock/) — Composer manages WP core + plugins, config reads from `.env`. See [WP plugin management](wp-plugin-management.md) for adding/removing plugins.

```
wordpress/
├── composer.json         # Pins WP core + all plugins
├── composer.lock         # Locked versions (committed)
├── config/
│   └── application.php   # Main config — reads .env
├── web/
│   ├── wp/               # WP core (gitignored, Composer-managed)
│   ├── app/plugins/      # Plugins (gitignored, Composer-managed)
│   ├── index.php         # Bedrock loader
│   └── wp-config.php     # Tiny delegator to config/application.php
└── wp-cli.yml            # Tells WP-CLI where WP core lives
```

### OJS: config templating

OJS config is generated from `docker/ojs/config.inc.php.tmpl` by the entrypoint script. Environment variables are substituted at container start. OJS installs automatically on first boot (no wizard).

## Bind-mounted plugins

Edits on your host are reflected immediately in the containers:

| Host path | Container path |
|-----------|---------------|
| `plugins/wpojs-sync/` | WP: `/var/www/html/web/app/plugins/wpojs-sync/` |
| `plugins/wpojs-subscription-api/` | OJS: `/var/www/html/plugins/generic/wpojsSubscriptionApi/` |

## Environment variables

All config is in `.env` (gitignored). See `.env.example` for the full list. Key groups:

- **WP (Bedrock):** `DB_*`, `WP_HOME`, `WP_SITEURL`, `WP_ENV`, auth salts
- **WP-OJS integration:** `WPOJS_API_KEY`, `WPOJS_BASE_URL`
- **OJS:** `OJS_DB_*`, `OJS_BASE_URL`, `OJS_TIMEZONE`, `OJS_ADMIN_*`
- **OJS email:** `OJS_SMTP_*`, `OJS_MAIL_FROM` — see [email setup](email-setup.md) for SMTP relay options
- **OJS security:** `WPOJS_API_KEY_SECRET`, `WPOJS_ALLOWED_IPS`
- **WP-OJS UI messages:** `WPOJS_WP_MEMBER_URL`, `WPOJS_SUPPORT_EMAIL`
