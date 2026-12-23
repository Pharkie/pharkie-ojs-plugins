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
# files_tar_ok <encrypted-file> <label> [second-tree-prefix [count-file]]
#   Decrypts to a pipe and lists the whole archive (checks the gzip stream and the
#   tar structure in one pass), then insists on at least one regular file: an
#   archive of nothing but directories clears any size floor and restores nothing.
#   With a prefix (public/), there are two trees, ./ and the prefix, and each
#   must hold at least one regular file. With a count file (the number of files
#   the last saved archive held under the prefix), refuses a count under
#   SHRINK_PERCENT of it: a loss there is too small to show in the total size.
#   No count file passes. Sets FILES_PREFIX_COUNT for the caller to save once
#   the archive is kept.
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
  # Fail closed: a size that is empty or not a number must reject, never pass
  # (a `[ "" -lt 100 ]` is a test error, which `if` reads as false).
  case "$size" in
    ''|*[!0-9]*) log "  $label REJECTED: size '$size' is not a number"; return 1 ;;
  esac
  case "$SHRINK_PERCENT" in
    ''|*[!0-9]*) log "  $label REJECTED: OJS_BACKUP_SHRINK_PERCENT='$SHRINK_PERCENT' is not a whole number"; return 1 ;;
  esac
  if [ "$size" -lt "$floor" ]; then
    log "  $label REJECTED: $size bytes, below the $floor-byte floor"
    return 1
  fi
  [ "$SHRINK_PERCENT" -le 0 ] && return 0
  # The baseline is the newest kept archive, so this catches a sudden collapse,
  # not a slow decline.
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
  local file="$1" label="$2" prefix="${3:-}" countfile="${4:-}" prev min main out counts rcs rc_openssl rc_tar total regular under errexit
  # Restore the caller's errexit rather than assuming it was on.
  case "$-" in *e*) errexit=1 ;; *) errexit=0 ;; esac
  set +e
  # Counts come straight from the pipe (no list written to disk). stderr of
  # openssl and tar is left to the backup log so a failure says why; it carries
  # messages, never file contents or the key.
  out=$(openssl enc -aes-256-cbc -d -pbkdf2 -pass file:"$KEY_FILE" -in "$file" \
    | tar tzvf - \
    | awk -v p="$prefix" '{t++} /^-/{r++; if (p != "" && index($0, " " p)) u++; else if (index($0, " ./")) m++} END{print t+0, r+0, u+0, m+0}'
    echo "rc ${PIPESTATUS[0]} ${PIPESTATUS[1]}")
  if [ "$errexit" = "1" ]; then set -e; fi
  counts=$(echo "$out" | sed -n 1p)
  rcs=$(echo "$out" | sed -n 2p)
  rc_openssl=$(echo "$rcs" | cut -d' ' -f2); rc_tar=$(echo "$rcs" | cut -d' ' -f3)
  read -r total regular under main <<< "$counts"
  case "$rc_openssl$rc_tar$total$regular$under$main" in
    ''|*[!0-9]*) log "  $label REJECTED: read-back gave no usable result"; return 1 ;;
  esac
  if [ "$rc_openssl" -ne 0 ] || [ "$rc_tar" -ne 0 ]; then
    log "  $label REJECTED: could not be decrypted and read back (openssl=$rc_openssl tar=$rc_tar)"
    return 1
  fi
  if [ "$regular" -lt 1 ]; then
    log "  $label REJECTED: $total entries and not one of them a file"
    return 1
  fi
  if [ -n "$prefix" ]; then
    if [ "$main" -lt 1 ]; then
      log "  $label REJECTED: not one file under ./"
      return 1
    fi
    if [ "$under" -lt 1 ]; then
      log "  $label REJECTED: not one file under $prefix"
      return 1
    fi
  fi
  if [ -n "$countfile" ] && [ -f "$countfile" ] && [ "$SHRINK_PERCENT" -gt 0 ]; then
    prev=$(cat "$countfile")
    case "$prev" in
      ''|*[!0-9]*) log "  $label REJECTED: $countfile does not hold a number; re-run once with OJS_BACKUP_SHRINK_PERCENT=0"; return 1 ;;
    esac
    min=$(( 10#$prev * SHRINK_PERCENT / 100 ))
    if [ "$under" -lt "$min" ]; then
      log "  $label REJECTED: $under files under $prefix against $prev last time, under ${SHRINK_PERCENT}% of it ($min)"
      log "  If that loss is real and expected, re-run once with OJS_BACKUP_SHRINK_PERCENT=0,"
      log "  then find out what removed the files. Do not leave the override in the crontab."
      return 1
    fi
  fi
  # shellcheck disable=SC2034  # read by the caller
  FILES_PREFIX_COUNT=$under
  log "  $label verified: $regular files in $total entries, read end to end"
  return 0
}
