#!/bin/bash
# Sourced by backup-ojs-db.sh (and its test). How many local weekly files
# tarballs rotation may keep.
#
# weekly_files_keep <backup_dir> <weekly_dir> <keep_verified> <keep_unverified>
# prints <keep_verified> only when the marker upload-backup-r2.sh writes after a
# verified upload names the NEWEST local weekly tarball; in every other case (no
# marker, stale marker, R2 off, no tarball) prints <keep_unverified>.
weekly_files_keep() {
  local backup_dir="$1" weekly_dir="$2" keep="$3" keep_unverified="$4" newest
  newest=$(ls -t "$weekly_dir"/ojs-files-weekly-*.tar.gz.enc 2>/dev/null | head -1 || true)
  if [ -n "$newest" ] && [ -f "$backup_dir/.r2-weekly-files-verified" ] \
     && [ "$(cat "$backup_dir/.r2-weekly-files-verified")" = "$(basename "$newest")" ]; then
    echo "$keep"
  else
    echo "$keep_unverified"
  fi
}
