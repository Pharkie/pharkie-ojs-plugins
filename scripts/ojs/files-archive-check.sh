#!/bin/bash
# Sourced by backup-ojs-db.sh (and its test). Read-back checks for the OJS files
# archive, so a bad one is rejected while it still has its .tmp name and never
# replaces the good daily copy, is never promoted to weekly and never goes off site.
#
# Needs from the caller: log(), KEY_FILE. Never prints the key or any file content.
#
# files_size_ok <bytes> <dir> <glob> <absolute-floor> <label>
#   Refuses an archive below the floor, or one under SHRINK_PERCENT of the newest
#   existing archive matching <glob> in <dir> (the candidate is still named .tmp,
#   so it cannot match itself). The floor is all the first archive is judged by.
# files_tar_ok <encrypted-file> <label>
#   Decrypts to a pipe and lists the whole archive (checks the gzip stream and the
#   tar structure in one pass), then insists on at least one regular file: an
#   archive of nothing but directories clears any size floor and restores nothing.
# Both return 1 on rejection; the caller defers the failure to the end of the night.

SHRINK_PERCENT="${OJS_BACKUP_SHRINK_PERCENT:-50}"

files_file_size() { stat -c%s "$1" 2>/dev/null || stat -f%z "$1" 2>/dev/null || echo 0; }

files_previous_size() {
  local dir="$1" pattern="$2" newest
  # shellcheck disable=SC2086  # deliberate glob expansion of $pattern
  # shellcheck disable=SC2012
  newest=$(ls -t $dir/$pattern 2>/dev/null | sed -n 1p || true)
  if [ -n "$newest" ] && [ -f "$newest" ]; then files_file_size "$newest"; else echo 0; fi
}

files_size_ok() {
  local size="$1" dir="$2" pattern="$3" floor="$4" label="$5" prev min
  if [ "$size" -lt "$floor" ]; then
    log "  $label REJECTED: $size bytes, below the $floor-byte floor"
    return 1
  fi
  [ "$SHRINK_PERCENT" -le 0 ] && return 0
  prev=$(files_previous_size "$dir" "$pattern")
  [ "$prev" -le 0 ] && return 0
  min=$(( prev * SHRINK_PERCENT / 100 ))
  if [ "$size" -lt "$min" ]; then
    log "  $label REJECTED: $size bytes against $prev last time, under ${SHRINK_PERCENT}% of it ($min)"
    log "  If that shrink is real and expected, re-run once with OJS_BACKUP_SHRINK_PERCENT=0,"
    log "  then find out what removed the data. Do not leave the override in the crontab."
    return 1
  fi
  return 0
}

files_tar_ok() {
  local file="$1" label="$2" listing total regular rc_openssl rc_tar errexit
  # Restore the caller's errexit rather than assuming it was on.
  case "$-" in *e*) errexit=1 ;; *) errexit=0 ;; esac
  listing=$(mktemp)
  set +e
  openssl enc -aes-256-cbc -d -pbkdf2 -pass file:"$KEY_FILE" -in "$file" 2>/dev/null \
    | tar tzvf - > "$listing" 2>/dev/null
  local TARC=("${PIPESTATUS[@]}")
  if [ "$errexit" = "1" ]; then set -e; fi
  rc_openssl=${TARC[0]}; rc_tar=${TARC[1]}
  total=$(wc -l < "$listing" 2>/dev/null || echo 0)
  regular=$(grep -c '^-' "$listing" 2>/dev/null || true)
  rm -f "$listing"
  if [ "$rc_openssl" -ne 0 ] || [ "$rc_tar" -ne 0 ]; then
    log "  $label REJECTED: could not be decrypted and read back (openssl=$rc_openssl tar=$rc_tar)"
    return 1
  fi
  if [ "${regular:-0}" -lt 1 ]; then
    log "  $label REJECTED: $total entries and not one of them a file"
    return 1
  fi
  log "  $label verified: $regular files in $total entries, read end to end"
  return 0
}
