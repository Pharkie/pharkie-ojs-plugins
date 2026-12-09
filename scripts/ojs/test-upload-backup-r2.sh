#!/bin/bash
# Rehearses upload-backup-r2.sh against a throwaway directory, with a fake
# rclone that treats R2:<bucket>/<prefix> as a local folder. No network, no box.
# Usage: scripts/ojs/test-upload-backup-r2.sh   (exit 0 = all assertions held)
set -eo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
B="$T/backups"; R="$T/r2"; mkdir -p "$B/daily" "$B/weekly" "$R"

# Fake rclone: version, lsf, copy, delete over local folders (R2:b/p/x -> $FAKE_R2/b/p/x).
# FAKE_NOCOPY=1 makes `copy` a no-op (an upload that did not land); FAKE_FAILCOPY=1
# makes it exit 1 (rclone failing).
cat > "$T/rclone" <<'FAKE'
#!/bin/bash
map() { echo "${1/R2:/$FAKE_R2/}"; }
case "$1" in
  version) echo "rclone v1.73.2" ;;
  lsf)
    shift; fmt=""; minage=""; args=()
    while [ $# -gt 0 ]; do case "$1" in
      --format) fmt="$2"; shift 2 ;; --separator) shift 2 ;;
      --min-age) minage="${2%d}"; shift 2 ;; -R|--files-only) shift ;; *) args+=("$1"); shift ;; esac; done
    d=$(map "${args[0]}"); [ -d "$d" ] || exit 0
    for f in "$d"/*; do [ -f "$f" ] || continue
      if [ -n "$minage" ]; then [ -n "$(find "$f" -mtime +"$minage")" ] || continue; fi
      if [ "$fmt" = "sp" ]; then echo "$(wc -c < "$f" | tr -d ' ') $(basename "$f")"; else basename "$f"; fi
    done ;;
  copy)
    src="$2"; dst=$(map "$3"); shift 3; inc=(); dry=""
    while [ $# -gt 0 ]; do case "$1" in --include) inc+=("$2"); shift 2 ;; --dry-run) dry=1; shift ;; *) shift ;; esac; done
    [ -n "$FAKE_FAILCOPY" ] && exit 1
    mkdir -p "$dst"
    for f in "$src"/*; do [ -f "$f" ] || continue; n=$(basename "$f")
      for p in "${inc[@]}"; do case "$n" in $p)
        if [ -z "$dry" ] && [ -z "$FAKE_NOCOPY" ]; then cp "$f" "$dst/$n"; fi
        echo "copy $n" >> "$FAKE_LOG"; break ;; esac; done
    done ;;
  delete) echo "delete $2" >> "$FAKE_LOG" ;;
esac
FAKE
chmod +x "$T/rclone"
printf '%s\n' BACKUP_R2_ENABLED=true BACKUP_R2_ACCOUNT_ID=x BACKUP_R2_ACCESS_KEY_ID=x \
  BACKUP_R2_SECRET_ACCESS_KEY=x BACKUP_R2_BUCKET=bkt > "$T/env"
export FAKE_R2="$R" FAKE_LOG="$T/log" OJS_BACKUP_DIR="$B" OJS_BACKUP_ENV_FILE="$T/env" RCLONE_BIN="$T/rclone"
: > "$FAKE_LOG"
fail() { echo "FAIL: $*"; exit 1; }
run() { "$HERE/upload-backup-r2.sh" "$@" >"$T/out" 2>&1; }
W=ojs-files-weekly-20261206.tar.gz.enc

echo d > "$B/daily/ojs-20261208.sql.gz.enc"
echo d > "$B/daily/ojs-files-20261208.tar.gz.enc"
echo w > "$B/weekly/ojs-weekly-20261206.sql.gz.enc"
head -c 5000 /dev/zero > "$B/weekly/$W"

# 1. Weekly files tarball goes up, daily one does not, marker written.
run || { cat "$T/out"; fail "real run"; }
[ -f "$R/bkt/ojs/weekly/$W" ] || fail "weekly files not uploaded"
[ ! -e "$R/bkt/ojs/daily/ojs-files-20261208.tar.gz.enc" ] || fail "daily files uploaded"
[ "$(cat "$B/.r2-weekly-files-verified")" = "$W" ] || fail "no marker"

# 2. A dry run writes nothing and leaves the marker alone.
rm -f "$B/.r2-weekly-files-verified"; run --dry-run || { cat "$T/out"; fail "dry run"; }
[ ! -f "$B/.r2-weekly-files-verified" ] || fail "dry run wrote a marker"

# 3. Failure paths. Each starts from a REAL run, so the marker exists and the
# assertion that it goes away is not vacuous.
good_run() { cp "$B/weekly/$W" "$R/bkt/ojs/weekly/$W"; rm -f "$B/.r2-weekly-files-verified"
  run || { cat "$T/out"; fail "setup run"; }; [ -f "$B/.r2-weekly-files-verified" ] || fail "setup: no marker"; }
# 3a. Object short in R2 (copy lands nothing, old short object stays).
good_run; head -c 10 /dev/zero > "$R/bkt/ojs/weekly/$W"
rc=0; FAKE_NOCOPY=1 run || rc=$?
[ "$rc" = 1 ] || fail "short object exited $rc"
grep -q "not in R2 at its full size" "$T/out" || fail "short: no error line"
[ ! -f "$B/.r2-weekly-files-verified" ] || fail "short: marker survived"
# 3b. Object absent from R2.
good_run; rm "$R/bkt/ojs/weekly/$W"
rc=0; FAKE_NOCOPY=1 run || rc=$?
[ "$rc" = 1 ] || fail "absent object exited $rc"
grep -q "absent" "$T/out" || fail "absent: no error line"
[ ! -f "$B/.r2-weekly-files-verified" ] || fail "absent: marker survived"
# 3c. rclone copy itself fails: red, and the daily dumps' verify is never reached.
good_run
rc=0; FAKE_FAILCOPY=1 run || rc=$?
[ "$rc" = 1 ] || fail "failed copy exited $rc"
grep -q "R2 off-site FAILED" "$T/out" || fail "failed copy: no error line"
cp "$B/weekly/$W" "$R/bkt/ojs/weekly/$W"

# 3d. The keep-count decision backup-ojs-db.sh rotates by.
. "$HERE/weekly-files-keep.sh"
keep() { weekly_files_keep "$B" "$B/weekly" 1 2; }
good_run;                                   [ "$(keep)" = 1 ] || fail "verified newest should keep 1"
echo ojs-files-weekly-20261129.tar.gz.enc > "$B/.r2-weekly-files-verified"
                                            [ "$(keep)" = 2 ] || fail "stale marker should keep 2"
rm "$B/.r2-weekly-files-verified";          [ "$(keep)" = 2 ] || fail "no marker (R2 off) should keep 2"
rm "$B"/weekly/ojs-files-weekly-*;          [ "$(keep)" = 2 ] || fail "no tarball should keep 2"
head -c 5000 /dev/zero > "$B/weekly/$W"

# 4. Expiry guard with a few very large objects among many small ones: 20 old
# objects due is over the cap, so none is deleted and the run exits 20.
for i in $(seq 1 20); do f="$R/bkt/ojs/weekly/old-$i.tar.gz.enc"; echo o > "$f"; touch -t 202501010000 "$f"; done
: > "$FAKE_LOG"; rc=0; run || rc=$?
[ "$rc" = 20 ] || fail "cap run exited $rc, wanted 20"
grep -q "Deleting none of them" "$T/out" || fail "cap did not refuse"
! grep -q '^delete' "$FAKE_LOG" || fail "deleted despite cap"

# 5. Steady state (three due, one Sunday's worth, above the floor): expires.
rm "$R"/bkt/ojs/weekly/old-*
for i in 1 2 3; do f="$R/bkt/ojs/weekly/old-$i.tar.gz.enc"; echo o > "$f"; touch -t 202501010000 "$f"; done
for i in $(seq 1 12); do echo n > "$R/bkt/ojs/weekly/new-$i.sql.gz.enc"; done
: > "$FAKE_LOG"; run || { cat "$T/out"; fail "steady-state expiry"; }
grep -q '^delete' "$FAKE_LOG" || fail "steady-state expiry did not delete"
echo "OK: all assertions held"
