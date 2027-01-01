#!/bin/bash
# OJS config templating + automated install.
# Generates config.inc.php from environment variables, then hands off to PKP startup.
# If OJS is not yet installed, runs the install wizard via curl in the background.
set -e

CONFIG=/var/www/html/config.inc.php
TEMPLATE=/etc/ojs/config.inc.php.tmpl

# Generate app_key if not set (OJS 3.5 / Laravel encryption requirement)
if [ -z "$OJS_APP_KEY" ]; then
  export OJS_APP_KEY=$(head -c 32 /dev/urandom | base64 | tr -d '/+=' | head -c 32)
fi

# allowed_hosts: the base URL's host, plus the names the box's own checks use
# (monitor-safe.sh and setup.sh call http://localhost:80 and http://ojs:80; the
# published port is localhost:8081). Never empty (CVE-2025-67891).
if [ -z "${OJS_ALLOWED_HOSTS:-}" ]; then
  OJS_HOST=$(printf '%s' "$OJS_BASE_URL" | sed -E 's#^[a-zA-Z]+://([^/:]+).*#\1#')
  export OJS_ALLOWED_HOSTS="[\"$OJS_HOST\", \"localhost\", \"localhost:8081\", \"ojs\"]"
fi

# Only the variables we actually use in the template — envsubst replaces ALL ${} by
# default, which blanks out anything not in the environment.
VARS='$OJS_APP_KEY $OJS_BASE_URL $OJS_ALLOWED_HOSTS $OJS_TIMEZONE $OJS_DB_HOST $OJS_DB_USER $OJS_DB_PASSWORD $OJS_DB_NAME'
VARS="$VARS "'$OJS_API_KEY_SECRET $OJS_MAIL_FROM $OJS_SMTP_ENABLED $OJS_SMTP_HOST'
VARS="$VARS "'$OJS_SMTP_PORT $OJS_SMTP_AUTH $OJS_SMTP_USER $OJS_SMTP_PASSWORD $WPOJS_ALLOWED_IPS $WPOJS_TRUSTED_PROXIES'
VARS="$VARS "'$WPOJS_WP_MEMBER_URL $WPOJS_SUPPORT_EMAIL $OJS_ARCHIVE_MOVED_TO'
VARS="$VARS "'$OJS_OFFSITE_BUCKET $OJS_OFFSITE_REGION $OJS_OFFSITE_ACCESS_KEY_ID $OJS_OFFSITE_SECRET_ACCESS_KEY'
# UI messages are stored in plugin_settings (DB), not config.inc.php.
# See setup-ojs.sh for how instance-specific defaults are written.

# Wait for the database. Everything below reads it (installed or not, the
# version gate), so OJS never starts without one: after two minutes the
# container exits and Docker's restart policy starts it again. On a server
# reboot, containers start together and OJS can beat the database.
db_raw() {
  mysql --skip-ssl --connect-timeout=5 -N -h "$OJS_DB_HOST" -u "$OJS_DB_USER" -p"$OJS_DB_PASSWORD" "$OJS_DB_NAME" \
    -e "$1"
}
db() { db_raw "$1" 2>/dev/null; }
echo "[OJS] Waiting for database..."
DB_WAIT_UNTIL=$((SECONDS + 120))
until DB_ERR=$(db_raw "SELECT 1" 2>&1 >/dev/null); do
  if [ "$SECONDS" -ge "$DB_WAIT_UNTIL" ]; then
    echo "[OJS] ERROR: no database after 120s. The last error: $(printf '%s\n' "$DB_ERR" | grep -iv warning | tail -1)" >&2
    echo "[OJS] Exiting; Docker starts the container again." >&2
    exit 1
  fi
  sleep 2
done
echo "[OJS] Database ready."

# Installed means the database holds OJS's tables. Ask the database, not the
# config file (re-templated on every start). Install only into a database
# with no tables at all: never after a failed query, and never into one that
# has tables but no journals table (part-restored, or not OJS's). Either
# would start Apache with installed = Off and run the installer over it.
DB_TABLES=$(db "SELECT COUNT(*), COALESCE(SUM(table_name = 'journals'), 0)
                FROM information_schema.tables WHERE table_schema = DATABASE()") || DB_TABLES=""
read -r DB_TABLE_COUNT DB_HAS_JOURNALS <<< "$DB_TABLES" || true
if [ "${DB_HAS_JOURNALS:-}" = 1 ]; then
  NEEDS_INSTALL=false
elif [ "${DB_TABLE_COUNT:-}" = 0 ]; then
  NEEDS_INSTALL=true
elif [ -z "$DB_TABLES" ]; then
  echo "[OJS] ERROR: could not read the database to tell whether OJS is installed. Exiting; Docker starts the container again." >&2
  exit 1
else
  echo "[OJS] ERROR: the database holds tables ($DB_TABLE_COUNT) but no journals table: part-restored, or not OJS's. Not installing over it. Exiting." >&2
  exit 1
fi

# --- Sync the OJS code from the image into the ojs_data volume ---
# /var/www/html is a named volume, and Docker fills a named volume from the
# image only when the volume is created: a new image alone leaves the old OJS
# running. The image keeps its patched code in /opt/ojs-code (Dockerfile), and
# this copies it in whenever the image's code id differs from the one the
# volume last received. Left alone: config.inc.php (templated below), cache/
# (emptied after a sync), public/ (uploaded logos, images, CSS), everything
# mounted below /var/www/html (the bind-mounted plugins and API handlers), and
# anything the image does not ship at the top level or as a plugin (a plugin
# installed by hand, a site verification file). Everything else is the image's,
# so a file edited by hand in the code tree is replaced by the next new image.
# BEGIN code sync functions (docker/ojs/tests/code-sync.test.sh runs these)
# What in DEST the sync leaves alone, one path per line, relative to DEST.
code_sync_kept() {  # SRC DEST
  local src=$1 dest=$2 entry mnt
  printf '%s\n' /config.inc.php /cache/ /public/ /.ojs-code-id
  # Mount points below DEST: never written into, never deleted. mountinfo
  # writes a space as \040, which %b turns back.
  awk -v d="$dest/" 'index($5, d) == 1 { print $5 }' /proc/self/mountinfo | while IFS= read -r mnt; do
    printf '%b\n' "${mnt#"$dest"}"
  done
  # A symlink counts even when it points nowhere.
  for entry in "$dest"/* "$dest"/.[!.]* "$dest"/plugins/* "$dest"/plugins/*/*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    [ -e "$src${entry#"$dest"}" ] || [ -L "$src${entry#"$dest"}" ] || printf '%s\n' "${entry#"$dest"}"
  done
}
# An rsync filter rule that excludes PATH and nothing else. rsync reads *, ?
# and [ as wildcards, and once a pattern holds one, \ as their escape: left
# as it is, a kept "verify[1].html" would match nothing and be deleted, and a
# kept "inde?.php" would also shelter index.php from the update.
code_sync_rule() {  # PATH
  case "$1" in
    *[[*?]*) printf -- '- %s\n' "$(printf '%s' "$1" | sed 's/[][*?\\]/\\&/g')" ;;
    *) printf -- '- %s\n' "$1" ;;
  esac
}
# Copy SRC's code over DEST, keeping what code_sync_kept lists. rsync's
# report goes to LOG.
code_sync() {  # SRC DEST LOG
  local src=$1 dest=$2 log=$3 filter path rc=0
  filter=$(mktemp)
  code_sync_kept "$src" "$dest" | sort -u | while IFS= read -r path; do code_sync_rule "$path"; done > "$filter"
  rsync -a --delete --filter="merge $filter" --stats "$src/" "$dest/" > "$log" 2>&1 || rc=$?
  rm -f "$filter"
  return "$rc"
}
# END code sync functions

CODE_SRC=/opt/ojs-code
CODE_ID_MARK=/var/www/html/.ojs-code-id
ojs_release() { sed -n 's:.*<release>\(.*\)</release>.*:\1:p' "$1/dbscripts/xml/version.xml" 2>/dev/null | head -1; }
if [ -d "$CODE_SRC" ] && [ -f /opt/ojs-code.id ]; then
  WANT_ID=$(cat /opt/ojs-code.id)
  HAVE_ID=$(cat "$CODE_ID_MARK" 2>/dev/null || true)
  if [ "$WANT_ID" != "$HAVE_ID" ]; then
    echo "[OJS] Syncing OJS code into the volume: OJS $(ojs_release /var/www/html) -> $(ojs_release "$CODE_SRC") (code ${HAVE_ID:-none} -> $WANT_ID)"
    echo "[OJS]   Kept as they are: $(code_sync_kept "$CODE_SRC" /var/www/html | sort -u | tr '\n' ' ')"
    SYNC_LOG=$(mktemp)
    if ! code_sync "$CODE_SRC" /var/www/html "$SYNC_LOG"; then
      cat "$SYNC_LOG" >&2
      echo "[OJS] ERROR: the code sync failed (above). The volume is part-synced; the next start tries again." >&2
      exit 1
    fi
    grep -E '^Number of (created|deleted|regular files transferred)' "$SYNC_LOG" | sed 's/^/[OJS]   /'
    rm -f "$SYNC_LOG"
    # Compiled templates, LESS output and data caches were built from the old code
    find /var/www/html/cache -type f -delete 2>/dev/null || true
    echo "$WANT_ID" > "$CODE_ID_MARK"
    echo "[OJS] Code sync complete: OJS $(ojs_release /var/www/html)."
  fi
else
  echo "[OJS] WARNING: this image has no /opt/ojs-code, so the volume keeps the code it has (OJS $(ojs_release /var/www/html))." >&2
fi

# Install Stripe vendor deps (built into image, copied to bind-mounted plugin dir)
if [ -d /opt/stripe-vendor ] && [ -d /var/www/html/plugins/paymethod/stripe ]; then
  if [ ! -f /var/www/html/plugins/paymethod/stripe/vendor/autoload.php ]; then
    cp -r /opt/stripe-vendor /var/www/html/plugins/paymethod/stripe/vendor
    echo "[OJS] Stripe vendor deps installed."
  fi
fi

# OJS core patches. The image's code is already patched (the build fails on a
# patch that misses), so after a sync these say "already applied"; they run
# again for code that reached the volume some other way. A miss here is logged
# as an error and the site starts without that patch.
if [ -d /opt/ojs-patches ]; then
  for patch in /opt/ojs-patches/*.php; do
    [ -f "$patch" ] || continue
    php "$patch" || echo "[OJS] ERROR: core patch $(basename "$patch") did not apply (see above). Starting without it." >&2
  done
fi

# Always re-template config from environment (picks up SMTP, API key, URL changes on restart)
echo "[OJS] Generating config.inc.php from template..."
envsubst "$VARS" < "$TEMPLATE" > "$CONFIG"
# PKP's guard must be line 1: with it, Apache running the file as PHP prints
# nothing; without it the whole config is served as text. Never start without it.
if [ "$(head -n 1 "$CONFIG")" != '; <?php exit; // DO NOT DELETE?>' ]; then
  echo "[OJS] ERROR: line 1 of the rendered config.inc.php is not PKP's guard line. The config would be served as text. Exiting." >&2
  exit 1
fi
# Template has "installed = Off". If DB says OJS is installed, flip it to On.
if [ "$NEEDS_INSTALL" = false ]; then
  sed -i 's/^installed = Off/installed = On/' "$CONFIG"
  echo "[OJS] Config re-templated (installed = On, DB already has data)."
else
  echo "[OJS] Fresh install — config templated (installed = Off)."
fi
# Behind a reverse proxy (Caddy) that terminates SSL, Apache sees HTTP.
# OJS checks $_SERVER['HTTPS'] to decide protocol for asset URLs.
# Set HTTPS=on in Apache when X-Forwarded-Proto says https.
if echo "$OJS_BASE_URL" | grep -q '^https://'; then
  cat > /etc/apache2/conf-enabled/sea-https-proxy.conf <<'APACHE'
# Trust X-Forwarded-Proto from reverse proxy (Caddy).
# Sets HTTPS env var so PHP's $_SERVER['HTTPS'] = 'on'.
SetEnvIf X-Forwarded-Proto "https" HTTPS=on
APACHE
  echo "[OJS] Reverse proxy HTTPS detection enabled."
fi
chown www-data:www-data "$CONFIG" 2>/dev/null || true
chmod 640 "$CONFIG"

# Fix cache directories — Laravel's file cache writes to cache/opcache/XX/XX/
# (hex-prefixed subdirectories). These don't survive container restart because the
# ojs_data volume only has the base content. Pre-create all 256 two-char hex dirs.
mkdir -p /var/www/html/cache/opcache
for prefix in $(printf '%02x\n' $(seq 0 255)); do
  mkdir -p "/var/www/html/cache/opcache/$prefix"
done
# Fix ownership — CLI tools or cron running as root can create
# subdirectories owned by root, preventing Apache (www-data) from writing.
chown -R www-data:www-data /var/www/html/cache 2>/dev/null || true

# The scheduler ran as root until January 2027, and what it wrote under files_dir
# stayed root's: Apache's jobs could not move usage logs, and the scheduler,
# now www-data, could not add to its own task logs. Hand back only what is not
# already www-data's, in the folders the scheduler writes, not the whole volume.
# find does not follow symlinks and chown -h changes a link, not its target.
for dir in /var/www/files/usageStats /var/www/files/scheduledTaskLogs; do
  [ -d "$dir" ] || continue
  find "$dir" ! -user www-data -exec chown -h www-data:www-data {} + ||
    echo "[OJS] WARNING: could not give $dir back to www-data." >&2
done

# --- Hold until the database matches the code ---
# New code over an old database (or old code over a newer one) must not serve
# pages or run scheduled tasks. The upgrade itself is run by hand, once, after
# the backups (docs/ojs-upgrade.md): it changes the database for good, and a
# failed run is restored from backup, never retried. So this only waits, and
# starts Apache and cron when the versions match.
db_release() {
  db "SELECT CONCAT_WS('.', major, minor, revision, build) FROM versions
      WHERE product_type = 'core' AND product = 'ojs2' AND current = 1"
}
if [ "$NEEDS_INSTALL" = false ]; then
  CODE_RELEASE=$(ojs_release /var/www/html)
  DB_RELEASE=$(db_release || true)
  if [ -n "$CODE_RELEASE" ] && [ "$DB_RELEASE" != "$CODE_RELEASE" ]; then
    echo "[OJS] The database is OJS ${DB_RELEASE:-unknown} and the code is OJS $CODE_RELEASE."
    echo "[OJS] Holding Apache and cron until they match. To upgrade the database (docs/ojs-upgrade.md):"
    echo "[OJS]   docker compose exec -u www-data ojs php -d memory_limit=2048M tools/upgrade.php upgrade"
    waited=0
    while [ "$(db_release || true)" != "$CODE_RELEASE" ]; do
      sleep 5
      waited=$((waited + 5))
      if [ $((waited % 300)) -eq 0 ]; then
        echo "[OJS] Still holding: database OJS $(db_release || true), code OJS $CODE_RELEASE (${waited}s)."
      fi
    done
    # Caches written while the upgrade ran describe the old version
    find /var/www/html/cache -type f -delete 2>/dev/null || true
    chown -R www-data:www-data /var/www/html/cache 2>/dev/null || true
    echo "[OJS] Database is OJS $CODE_RELEASE. Starting."
  fi
fi

# Auto-install in background (after Apache starts)
if [ "$NEEDS_INSTALL" = true ]; then
  (
    echo "[OJS] Waiting for Apache to start..."
    for _ in $(seq 1 30); do
      if curl -sf -o /dev/null http://localhost:80/index/en/install 2>/dev/null; then
        break
      fi
      sleep 2
    done

    echo "[OJS] Running OJS install..."
    RESULT=$(curl -s -L \
      -X POST "http://localhost:80/index/en/install/install" \
      --data-urlencode "installing=0" \
      --data-urlencode "locale=en" \
      --data-urlencode "additionalLocales[]=en" \
      --data-urlencode "filesDir=/var/www/files" \
      --data-urlencode "adminUsername=${OJS_ADMIN_USER:?OJS_ADMIN_USER not set}" \
      --data-urlencode "adminPassword=${OJS_ADMIN_PASSWORD:?OJS_ADMIN_PASSWORD not set}" \
      --data-urlencode "adminPassword2=${OJS_ADMIN_PASSWORD}" \
      --data-urlencode "adminEmail=${OJS_ADMIN_EMAIL:?OJS_ADMIN_EMAIL not set}" \
      --data-urlencode "databaseDriver=mysqli" \
      --data-urlencode "databaseHost=${OJS_DB_HOST}" \
      --data-urlencode "databaseUsername=${OJS_DB_USER}" \
      --data-urlencode "databasePassword=${OJS_DB_PASSWORD}" \
      --data-urlencode "databaseName=${OJS_DB_NAME}" \
      --data-urlencode "oaiRepositoryId=ojs2.localhost" \
      --data-urlencode "enableBeacon=0" \
      --data-urlencode "timeZone=${OJS_TIMEZONE:?OJS_TIMEZONE not set}" \
      2>/dev/null)

    if echo "$RESULT" | grep -q "Installation of OJS has completed successfully"; then
      echo "[OJS] OJS install complete."
    else
      echo "[OJS] WARNING: OJS install may have failed. Check logs or run manually."
    fi
  ) &
fi

# Set up scheduled tasks cron (OJS uses cron, not a persistent job worker).
# The base PKP image has cron commented out in pkp-start; we start it ourselves.
# Cron doesn't inherit Docker env vars — pass heartbeat URL inline
CRON_LINE="0 * * * *   BETTERSTACK_HB_OJS_CRON=${BETTERSTACK_HB_OJS_CRON:-} /usr/local/bin/ojs-scheduler-heartbeat.sh"
# Create wrapper that distinguishes OJS 3.5 known fatal from real failures
cat > /usr/local/bin/ojs-scheduler-heartbeat.sh <<'WRAPPER'
#!/bin/bash
# As www-data, the user Apache runs as: run as root, it leaves folders under
# cache/ and files_dir that Apache cannot write. The full path matters: cron's
# PATH is /usr/bin:/bin, and runuser is in /usr/sbin.
OUTPUT=$(/usr/sbin/runuser -u www-data -- /usr/local/bin/php /var/www/html/lib/pkp/tools/scheduler.php run 2>&1)
EXIT=$?
HB="${BETTERSTACK_HB_OJS_CRON:-}"
if [ -z "$HB" ]; then exit $EXIT; fi
if [ $EXIT -eq 0 ]; then
  curl -sf "$HB" > /dev/null 2>&1
elif echo "$OUTPUT" | grep -q "NotFoundHttpException"; then
  # Known OJS 3.5 bug: tasks completed but fatal thrown after (no HTTP context)
  curl -sf "$HB" > /dev/null 2>&1
else
  # Real failure
  curl -sf -d "scheduler exit $EXIT" "$HB/fail" > /dev/null 2>&1
fi
WRAPPER
chmod +x /usr/local/bin/ojs-scheduler-heartbeat.sh
echo "$CRON_LINE" | crontab -
cron
# The heartbeat URL is a credential: anyone holding it can report the job as
# healthy. Log that it is set, never the URL.
echo "[OJS] Cron started: $(crontab -l | sed -E 's#(BETTERSTACK_HB_OJS_CRON=)[^[:space:]]+#\1(set)#')"
# Ping heartbeat on startup to prevent false alerts after container restart
if [ -n "$BETTERSTACK_HB_OJS_CRON" ]; then
  curl -sf "$BETTERSTACK_HB_OJS_CRON" > /dev/null && echo "[OJS] Heartbeat pinged." || true
fi

# Hand off to PKP's own startup (generates SSL certs, starts Apache)
exec /usr/local/bin/pkp-start
