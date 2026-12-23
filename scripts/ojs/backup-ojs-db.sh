#!/bin/bash
# Automated database backup (OJS + WordPress) + OJS files, with encryption and
# rotation. The files tarball holds /var/www/files (galleys, private uploads; as
# ./...) and /var/www/html/public (uploaded images, covers, site styles; as
# public/...). Runs ON the VPS (called by cron or manually).
#
# 🛑 UMAMI IS NOT BACKED UP HERE, AND THAT IS NOT A GAP. Umami and its database
# run in Harbour's harbour-infra stack, not this project's compose, and
# Harbour's nightly backup dumps that database with its own (umami_dump in
# scripts/infra/backup.sh, Pharkie/sea-harbour-private). Harbour owns it.
#
# Usage:
#   scripts/ojs/backup-ojs-db.sh              # Dump + compress + encrypt + rotate
#   scripts/ojs/backup-ojs-db.sh --dry-run    # Show what would happen
#
# Output: AES-256-CBC encrypted gzip files (.sql.gz.enc)
# Encryption key: /opt/backups/ojs/.backup-key (create once, back up separately)
#
# Retention: DB dumps 7 daily + 4 weekly; files tarball 1 daily + 1 weekly locally (Sunday dumps promoted),
# and the weekly files tarball also in R2 for 84 days.
# Backups stored in /opt/backups/ojs/
#
# Cron (installed by root using scripts/ojs/install-backup-cron.sh, checked by
# deploy.sh; <hb> is
# BETTERSTACK_HB_OJS_BACKUP from .env, and this script's exit status is the ping):
#   0 3 * * * /opt/pharkie-ojs-plugins/scripts/ojs/backup-ojs-db.sh >> /opt/backups/ojs/backup.log 2>&1 && curl -sf <hb> > /dev/null || curl -sf <hb>/fail > /dev/null
#
# To restore:
#   openssl enc -aes-256-cbc -d -pbkdf2 -in backup.sql.gz.enc -pass file:/path/to/.backup-key | gunzip | mariadb -u root -p"$PASS" ojs
# The files tarball has two roots: see docs/setup-guide.md, Restoring the files.
set -eo pipefail

BACKUP_DIR="/opt/backups/ojs"
DAILY_DIR="$BACKUP_DIR/daily"
WEEKLY_DIR="$BACKUP_DIR/weekly"
PROJECT_DIR="/opt/pharkie-ojs-plugins"
KEY_FILE="$BACKUP_DIR/.backup-key"
KEEP_DAILY=7
KEEP_DAILY_FILES=1
KEEP_WEEKLY=4
# OJS files tarball is ~4.3G and changes slowly (article galleys). Keep fewer
# copies than the DB dumps (78M, volatile subscription/payment data) to cap disk
# use. DB keeps its full 7 daily + 4 weekly. The files tarball keeps 1 daily and
# 1 weekly locally; the weekly one is also uploaded to R2 and kept there 84 days
# (upload-backup-r2.sh), so one week locally + 12 weeks off-site.
# The local weekly count only drops from 2 to 1 once the newest weekly tarball is
# verified in R2 (see the rotation below); until then it stays at 2.
KEEP_WEEKLY_FILES=1
KEEP_WEEKLY_FILES_UNVERIFIED=2
# shellcheck source=weekly-files-keep.sh
source "$(dirname "$0")/weekly-files-keep.sh"
# shellcheck source=files-archive-check.sh
source "$(dirname "$0")/files-archive-check.sh"
# Set when tonight's files archive was skipped or rejected. The failure is
# DEFERRED to the end so the rest of the night (off-site copy, rotation) still
# runs, and the script then exits 1 so the heartbeat is not pinged green.
FILES_FAILED=0
DRY_RUN=""

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
  esac
done

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }

# Check if a compose service is running. Retries 3× with backoff (5s, 10s, 20s)
# to ride out transient docker daemon hiccups — a missed check here would skip
# the entire backup for 24h.
check_container_running() {
  local service="$1"
  local attempt=1 max=3 delay=5 out rc
  while [ $attempt -le $max ]; do
    out=$(docker compose -f "$PROJECT_DIR/docker-compose.yml" -f "$PROJECT_DIR/docker-compose.staging.yml" \
      ps --services --status running 2>&1)
    rc=$?
    if [ $rc -eq 0 ] && grep -qx "$service" <<< "$out"; then
      return 0
    fi
    if [ $attempt -lt $max ]; then
      log "WARN: $service not running (attempt $attempt/$max, rc=$rc), retrying in ${delay}s..."
      sleep "$delay"
      delay=$(( delay * 2 ))
    else
      log "Final docker compose output (rc=$rc): ${out:-<empty>}"
    fi
    attempt=$(( attempt + 1 ))
  done
  return 1
}

# --- Load credentials ---
ENV_FILE="$PROJECT_DIR/.env"
if [ ! -f "$ENV_FILE" ]; then
  log "ERROR: $ENV_FILE not found"
  exit 1
fi
set -a
# shellcheck source=/dev/null  # the box's .env, which is not in git
source "$ENV_FILE"
set +a

if [ -z "$OJS_DB_PASSWORD" ]; then
  log "ERROR: OJS_DB_PASSWORD not set in $ENV_FILE"
  exit 1
fi
if [ -z "$WP_DB_PASSWORD" ]; then
  log "WARNING: WP_DB_PASSWORD not set — skipping WordPress backup"
fi

# --- Check encryption key ---
if [ ! -f "$KEY_FILE" ]; then
  log "ERROR: Encryption key not found at $KEY_FILE"
  log "Create one with: openssl rand -base64 32 > $KEY_FILE && chmod 600 $KEY_FILE"
  exit 1
fi

# --- Create directories ---
mkdir -p "$DAILY_DIR" "$WEEKLY_DIR"

# --- Clean orphaned .tmp files from previous failed/killed runs ---
# The atomic-write pattern (write .tmp → verify → mv) removes its own .tmp on
# normal error paths, but a SIGKILL (OOM) or the disk filling mid-write skips
# the cleanup and strands the .tmp. rotate() below matches only FINAL names, so
# these orphans accumulate forever — four 3.9G ojs-files .tmp orphans filled the
# disk to 100% on 2026-05-24 and took the DB containers unhealthy. Any .tmp older
# than an hour is necessarily orphaned: backups run daily via cron and finish in
# minutes, so nothing legitimate is mid-write at the start of a run.
if [ -z "$DRY_RUN" ]; then
  find "$DAILY_DIR" "$WEEKLY_DIR" -name '*.tmp' -type f -mmin +60 2>/dev/null \
    | while read -r orphan; do
        [ -z "$orphan" ] && continue
        log "Removing orphaned temp file: $(basename "$orphan") ($(du -h "$orphan" 2>/dev/null | cut -f1))"
        rm -f "$orphan"
      done
fi

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
DAY_OF_WEEK=$(date +%u)  # 1=Monday, 7=Sunday
DUMP_FILE="$DAILY_DIR/ojs-$TIMESTAMP.sql.gz.enc"

if [ -n "$DRY_RUN" ]; then
  log "DRY RUN: would dump to $DUMP_FILE"
  log "DRY RUN: would keep $KEEP_DAILY daily, $KEEP_WEEKLY weekly"
  log "DRY RUN: today is day-of-week $DAY_OF_WEEK (7=Sunday, would promote to weekly)"
  exit 0
fi

# --- Pre-flight: check Docker is running ---
if ! check_container_running ojs-db; then
  log "ERROR: ojs-db container is not running"
  exit 1
fi

# --- Dump + compress + encrypt (atomic: write to .tmp, rename on success) ---
log "Starting OJS database backup..."
START=$(date +%s)
TMP_FILE="${DUMP_FILE}.tmp"

docker compose -f "$PROJECT_DIR/docker-compose.yml" -f "$PROJECT_DIR/docker-compose.staging.yml" \
  exec -T ojs-db mariadb-dump \
  --single-transaction \
  --routines \
  --triggers \
  -u "${OJS_DB_USER:-ojs}" -p"$OJS_DB_PASSWORD" "${OJS_DB_NAME:-ojs}" \
  | gzip \
  | openssl enc -aes-256-cbc -pbkdf2 -pass file:"$KEY_FILE" -out "$TMP_FILE"

DUMP_SIZE=$(stat -c%s "$TMP_FILE" 2>/dev/null || stat -f%z "$TMP_FILE" 2>/dev/null)
ELAPSED=$(( $(date +%s) - START ))
log "Dump complete: $(numfmt --to=iec "$DUMP_SIZE" 2>/dev/null || echo "${DUMP_SIZE}B"), ${ELAPSED}s"

# --- Verify dump is not empty ---
if [ "$DUMP_SIZE" -lt 1024 ]; then
  log "ERROR: Dump file suspiciously small ($DUMP_SIZE bytes). Removing."
  rm -f "$TMP_FILE"
  exit 1
fi

# Verify we can decrypt it (round-trip check)
if ! openssl enc -aes-256-cbc -d -pbkdf2 -pass file:"$KEY_FILE" -in "$TMP_FILE" | gzip -t 2>/dev/null; then
  log "ERROR: Dump file failed decrypt+gzip integrity check. Removing."
  rm -f "$TMP_FILE"
  exit 1
fi

# Atomic rename — file only appears with final name after verification
mv "$TMP_FILE" "$DUMP_FILE"
log "Verified and saved: $DUMP_FILE"

# --- WordPress database backup (same pattern) ---
if [ -n "$WP_DB_PASSWORD" ]; then
  WP_DUMP_FILE="$DAILY_DIR/wp-$TIMESTAMP.sql.gz.enc"
  WP_TMP_FILE="${WP_DUMP_FILE}.tmp"

  if check_container_running wp-db; then
    log "Starting WordPress database backup..."
    WP_START=$(date +%s)
    docker compose -f "$PROJECT_DIR/docker-compose.yml" -f "$PROJECT_DIR/docker-compose.staging.yml" \
      exec -T wp-db mariadb-dump \
      --single-transaction \
      --routines \
      --triggers \
      -u "${WP_DB_USER:-wordpress}" -p"$WP_DB_PASSWORD" "${WP_DB_NAME:-wordpress}" \
      | gzip \
      | openssl enc -aes-256-cbc -pbkdf2 -pass file:"$KEY_FILE" -out "$WP_TMP_FILE"

    WP_DUMP_SIZE=$(stat -c%s "$WP_TMP_FILE" 2>/dev/null || stat -f%z "$WP_TMP_FILE" 2>/dev/null)
    WP_ELAPSED=$(( $(date +%s) - WP_START ))
    log "WP dump complete: $(numfmt --to=iec "$WP_DUMP_SIZE" 2>/dev/null || echo "${WP_DUMP_SIZE}B"), ${WP_ELAPSED}s"

    if [ "$WP_DUMP_SIZE" -lt 1024 ]; then
      log "WARNING: WP dump suspiciously small ($WP_DUMP_SIZE bytes). Removing."
      rm -f "$WP_TMP_FILE"
    elif ! openssl enc -aes-256-cbc -d -pbkdf2 -pass file:"$KEY_FILE" -in "$WP_TMP_FILE" | gzip -t 2>/dev/null; then
      log "WARNING: WP dump failed integrity check. Removing."
      rm -f "$WP_TMP_FILE"
    else
      mv "$WP_TMP_FILE" "$WP_DUMP_FILE"
      log "WP backup saved: $WP_DUMP_FILE"
    fi
  else
    log "WARNING: wp-db container not running — skipping WP backup"
  fi
fi

# --- OJS files backup (PDFs and HTML galleys, plus public/ uploads) ---
# How many files the last saved archive held under public/; see files_tar_ok.
PUBLIC_COUNT_FILE="$BACKUP_DIR/.files-public-count"
OJS_FILES_DUMP="$DAILY_DIR/ojs-files-$TIMESTAMP.tar.gz.enc"
OJS_FILES_TMP="${OJS_FILES_DUMP}.tmp"
if ! check_container_running ojs; then
  log "ERROR: OJS container not running, no files backup tonight"
  FILES_FAILED=1
# public/ lives in the code volume, not the files volume. An archive without it
# would pass for complete, so its absence fails the night like any bad archive.
elif ! docker compose -f "$PROJECT_DIR/docker-compose.yml" -f "$PROJECT_DIR/docker-compose.staging.yml" \
    exec -T ojs test -d /var/www/html/public; then
  log "ERROR: /var/www/html/public is missing from the ojs container (or could not be checked), no files backup tonight"
  FILES_FAILED=1
else
  log "Starting OJS files backup..."
  FILES_START=$(date +%s)
  # Exclude ephemeral dirs that race against the backup:
  #   scheduledTaskLogs/ — written by OJS scheduler every minute (tar exits 1 on "file changed as we read it")
  #   temp/              — in-flight uploads
  # Both are recreated automatically by OJS; excluding them is safe.
  # Tolerate tar exit code 1 (changed-files warning) but still fail on 2+ (fatal). Final dump-size
  # check + decrypt round-trip below catches a truly broken archive.
  set +e
  docker compose -f "$PROJECT_DIR/docker-compose.yml" -f "$PROJECT_DIR/docker-compose.staging.yml" \
    exec -T ojs tar czf - --warning=no-file-changed \
      --exclude='./scheduledTaskLogs' --exclude='./temp' \
      -C /var/www/files . \
      -C /var/www/html public \
    | openssl enc -aes-256-cbc -pbkdf2 -pass file:"$KEY_FILE" -out "$OJS_FILES_TMP"
  # Copy PIPESTATUS in ONE assignment. Every command resets it, an assignment
  # included, so a second read of ${PIPESTATUS[1]} is always empty: the test
  # below then errors ("integer expression expected") and lets a failed openssl
  # through.
  RCS=("${PIPESTATUS[@]}")
  TAR_RC=${RCS[0]}
  OPENSSL_RC=${RCS[1]:-1}
  set -e
  if [ "$OPENSSL_RC" -ne 0 ] || [ "$TAR_RC" -gt 1 ]; then
    log "ERROR: files backup pipeline failed (tar=$TAR_RC openssl=$OPENSSL_RC). Removing."
    rm -f "$OJS_FILES_TMP"; FILES_FAILED=1
  else
    FILES_SIZE=$(stat -c%s "$OJS_FILES_TMP" 2>/dev/null || stat -f%z "$OJS_FILES_TMP" 2>/dev/null)
    FILES_ELAPSED=$(( $(date +%s) - FILES_START ))
    log "Files backup complete: $(numfmt --to=iec "$FILES_SIZE" 2>/dev/null || echo "${FILES_SIZE}B"), ${FILES_ELAPSED}s"

    # Judged while still named .tmp: a bad archive never takes the final name, so
    # it cannot replace the good daily copy, be promoted to weekly or go off site.
    if ! files_size_ok "$FILES_SIZE" "$DAILY_DIR" "ojs-files-2*.tar.gz.enc" 100 "files backup"; then
      log "ERROR: files backup failed the size check. Removing."
      rm -f "$OJS_FILES_TMP"; FILES_FAILED=1
    elif ! files_tar_ok "$OJS_FILES_TMP" "files backup" public/ "$PUBLIC_COUNT_FILE"; then
      log "ERROR: files backup failed the archive check. Removing."
      rm -f "$OJS_FILES_TMP"; FILES_FAILED=1
    else
      mv "$OJS_FILES_TMP" "$OJS_FILES_DUMP"
      log "Verified and saved: $OJS_FILES_DUMP"
      echo "$FILES_PREFIX_COUNT" > "$PUBLIC_COUNT_FILE.tmp" && mv -f "$PUBLIC_COUNT_FILE.tmp" "$PUBLIC_COUNT_FILE" \
        || log "WARNING: could not save the public/ file count; the next night compares with an older one"
    fi
  fi
fi

# --- Promote Sunday dumps to weekly ---
if [ "$DAY_OF_WEEK" = "7" ]; then
  WEEKLY_FILE="$WEEKLY_DIR/ojs-weekly-$TIMESTAMP.sql.gz.enc"
  # cp to .tmp then mv: a disk-full cp must not leave a short file under its
  # final name, where the uploader would verify it by name and size and rotation
  # would then delete the good older copy. A stray .tmp is swept above.
  cp "$DUMP_FILE" "$WEEKLY_FILE.tmp" && mv -f "$WEEKLY_FILE.tmp" "$WEEKLY_FILE"
  log "Sunday: promoted OJS DB to weekly ($WEEKLY_FILE)"
  if [ -f "$WP_DUMP_FILE" ]; then
    cp "$WP_DUMP_FILE" "$WEEKLY_DIR/wp-weekly-$TIMESTAMP.sql.gz.enc.tmp" \
      && mv -f "$WEEKLY_DIR/wp-weekly-$TIMESTAMP.sql.gz.enc.tmp" "$WEEKLY_DIR/wp-weekly-$TIMESTAMP.sql.gz.enc"
    log "Sunday: promoted WP DB to weekly"
  fi
  if [ -f "$OJS_FILES_DUMP" ]; then
    cp "$OJS_FILES_DUMP" "$WEEKLY_DIR/ojs-files-weekly-$TIMESTAMP.tar.gz.enc.tmp" \
      && mv -f "$WEEKLY_DIR/ojs-files-weekly-$TIMESTAMP.tar.gz.enc.tmp" "$WEEKLY_DIR/ojs-files-weekly-$TIMESTAMP.tar.gz.enc"
    log "Sunday: promoted OJS files to weekly"
  fi
fi

# --- Off-site the dumps to Cloudflare R2 --------------------------------------
# Runs BEFORE rotation so that a dump can never be deleted locally in the same
# run that failed to copy it away. Dormant until BACKUP_R2_ENABLED=true, so this
# line is a no-op on a box that has not been configured yet.
#
# The failure is DEFERRED to the end rather than taken here, for the same reason
# Harbour's backup.sh defers its own: bailing out now would skip the rotation
# below, and a persistent off-site failure would then fill a 75 GB disk that
# already runs five databases. Trading a loud failure for a slow disk-fill is a
# bad trade. Everything after this point is cleanup, so it all still runs.
#
# Exit 20 is the uploader's EXPIRY_CAPPED_EXIT: tonight's dumps reached R2, but
# more was due for expiry than a night may delete, so it deleted none of it. Red
# too, under its own name: it wants a different response from a copy that never
# left the box.
R2_FATAL=0
EXPIRY_CAPPED=0
if [ -x "$PROJECT_DIR/scripts/ojs/upload-backup-r2.sh" ]; then
  r2_rc=0
  "$PROJECT_DIR/scripts/ojs/upload-backup-r2.sh" || r2_rc=$?
  case "$r2_rc" in
    0)  ;;
    20) EXPIRY_CAPPED=1 ;;
    *)  R2_FATAL=1 ;;
  esac
else
  log "WARNING: upload-backup-r2.sh not found or not executable — no off-site copy"
fi

# --- Rotate old backups ---
rotate() {
  local dir="$1" pattern="$2" keep="$3" label="$4"
  local count
  count=$(find "$dir" -name "$pattern" -type f 2>/dev/null | wc -l)
  if [ "$count" -gt "$keep" ]; then
    local to_delete=$(( count - keep ))
    find "$dir" -name "$pattern" -type f -printf '%T@ %p\n' \
      | sort -n | head -n "$to_delete" | awk '{print $2}' \
      | while read -r f; do
          log "Rotating $label: removing $(basename "$f")"
          rm -f "$f"
        done
  fi
}

rotate "$DAILY_DIR" "ojs-2*.sql.gz.enc" "$KEEP_DAILY" "daily OJS DB"
rotate "$DAILY_DIR" "wp-*.sql.gz.enc" "$KEEP_DAILY" "daily WP DB"
rotate "$DAILY_DIR" "ojs-files-*.tar.gz.enc" "$KEEP_DAILY_FILES" "daily OJS files"
rotate "$WEEKLY_DIR" "ojs-weekly-*.sql.gz.enc" "$KEEP_WEEKLY" "weekly OJS DB"
rotate "$WEEKLY_DIR" "wp-weekly-*.sql.gz.enc" "$KEEP_WEEKLY" "weekly WP DB"
# 🛑 The local weekly files tarball is the box's only copy until R2 has it. Drop
# to KEEP_WEEKLY_FILES only if upload-backup-r2.sh verified (by name and size)
# THE NEWEST tarball this run or an earlier one; otherwise (R2 off, upload failed,
# first run after the change) keep the older one too.
files_keep=$(weekly_files_keep "$BACKUP_DIR" "$WEEKLY_DIR" "$KEEP_WEEKLY_FILES" "$KEEP_WEEKLY_FILES_UNVERIFIED")
[ "$files_keep" = "$KEEP_WEEKLY_FILES" ] \
  || log "Weekly OJS files tarball not verified in R2: keeping $files_keep local copies"
rotate "$WEEKLY_DIR" "ojs-files-weekly-*.tar.gz.enc" "$files_keep" "weekly OJS files"

# The deferred exits from the off-site block. Non-zero is the whole alarm: the
# cron line pings the Better Stack heartbeat on this exit status and nothing
# else reads the log. Each is named separately because they mean different
# things and want different responses.
if [ "$R2_FATAL" -ne 0 ] || [ "$EXPIRY_CAPPED" -ne 0 ] || [ "$FILES_FAILED" -ne 0 ]; then
  if [ "$FILES_FAILED" -ne 0 ]; then
    log "ERROR: backup FAILED: tonight's OJS files archive was NOT saved (see above)."
    log "       The previous good copy is untouched; the files have no newer backup."
  fi
  if [ "$R2_FATAL" -ne 0 ]; then
    log "ERROR: backup FAILED — everything was written and verified on this box,"
    log "       but the off-site step failed (see its ERROR line above for which"
    log "       file). Whatever it names exists only on this box."
  fi
  if [ "$EXPIRY_CAPPED" -ne 0 ]; then
    log "ERROR: the R2 expiry was refused: more objects were due for deletion"
    log "       than a night may delete (see above). Tonight's dumps reached R2."
    log "       Each night stays red until the cause is found."
    log "       See docs/setup-guide.md, Off-site backups."
  fi
  exit 1
fi

log "Backup complete."
