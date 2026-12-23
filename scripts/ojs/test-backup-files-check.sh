#!/bin/bash
# shellcheck disable=SC2012  # ls on names this script made itself
# Rehearses the OJS files archive checks in backup-ojs-db.sh against a throwaway
# directory: a copy of the real script with its paths pointed at a temp folder,
# a fake docker that tars a fake files tree (or misbehaves on request), and
# shims for the GNU tools the box has and a Mac may not. No network, no box.
# Usage: scripts/ojs/test-backup-files-check.sh   (exit 0 = all assertions held)
set -eo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
B="$T/backups"; P="$T/project"; S="$T/bin"; TREE="$T/tree"; HTML="$T/html"
mkdir -p "$B/daily" "$B/weekly" "$P/scripts/ojs" "$S" "$TREE"
fail() { echo "FAIL: $*"; exit 1; }

# The script under test, with only its two absolute paths changed.
for f in backup-ojs-db.sh weekly-files-keep.sh files-archive-check.sh; do
  cp "$HERE/$f" "$P/scripts/ojs/$f"
done
sed -i.bak -e "s|^BACKUP_DIR=.*|BACKUP_DIR=\"$B\"|" -e "s|^PROJECT_DIR=.*|PROJECT_DIR=\"$P\"|" "$P/scripts/ojs/backup-ojs-db.sh"
echo "OJS_DB_PASSWORD=x" > "$P/.env"
openssl rand -base64 32 > "$B/.backup-key"

# Fake docker. FAKE_MODE picks what the files tar gives back; "good" runs the
# script's own tar command, with the container's two directories swapped for
# throwaway ones.
cat > "$S/docker" <<'FAKE'
#!/bin/bash
args="$*"
case "$args" in
  *"ps --services"*) echo ojs-db; [ -n "$FAKE_NO_OJS" ] || echo ojs ;;
  *mariadb-dump*) head -c 6000 /dev/urandom | base64 ;;
  *"exec -T ojs test -d /var/www/html/public"*) test -d "$FAKE_HTML/public" ;;
  *"exec -T ojs tar"*)
    case "$FAKE_MODE" in
      good)
        while [ "$1" != tar ]; do shift; done; shift
        a=()
        for x in "$@"; do
          case "$x" in
            --warning=*) ;;  # GNU only
            /var/www/files) a+=("$FAKE_TREE") ;;
            /var/www/html) a+=("$FAKE_HTML") ;;
            *) a+=("$x") ;;
          esac
        done
        tar "${a[@]}" ;;
      nopublic) tar czf - -C "$FAKE_TREE" . ;;
      nofiles)  mkdir -p "$FAKE_TREE.empty/sub"; tar czf - -C "$FAKE_TREE.empty" . -C "$FAKE_HTML" public ;;
      emptyroot) mkdir -p "$FAKE_TREE.empty/sub"; tar czf - -C "$FAKE_TREE.empty" . ;;
      truncated) tar czf - -C "$FAKE_TREE" . | head -c 200000 ;;
      shrunk)   mkdir -p "$FAKE_TREE.small"; echo tiny > "$FAKE_TREE.small/a.txt"; tar czf - -C "$FAKE_TREE.small" . -C "$FAKE_HTML" public ;;
    esac ;;
esac
FAKE
# Shims: no waiting on retries; it is always Sunday; GNU find -printf on BSD find.
printf '#!/bin/bash\nexit 0\n' > "$S/sleep"
cat > "$S/date" <<'FAKE'
#!/bin/bash
[ "$1" = "+%u" ] && echo 7 || exec /bin/date "$@"
FAKE
# Only where find has no -printf (BSD): on Linux, `stat -f` means file-system status.
if ! find /dev/null -printf x >/dev/null 2>&1; then
cat > "$S/find" <<'FAKE'
#!/bin/bash
a=(); pf=0
while [ $# -gt 0 ]; do
  if [ "$1" = "-printf" ]; then pf=1; shift 2; continue; fi
  a+=("$1"); shift
done
if [ $pf = 1 ]; then exec /usr/bin/find "${a[@]}" -exec stat -f '%m %N' {} \; ; fi
exec /usr/bin/find "${a[@]}"
FAKE
fi
chmod +x "$S"/*
export PATH="$S:$PATH" FAKE_TREE="$TREE" FAKE_HTML="$HTML"

# A files tree of incompressible content, so a truncated archive is really cut short.
mkdir -p "$TREE/journals/1/articles"
for i in 1 2 3 4 5 6; do head -c 50000 /dev/urandom > "$TREE/journals/1/articles/g$i.pdf"; done

# Invented uploads in public/, and code beside it that must stay out.
mkdir -p "$HTML/public/journals/1" "$HTML/public/site" "$HTML/classes"
echo cover > "$HTML/public/journals/1/cover.png"; echo css > "$HTML/public/site/style.css"
for i in 1 2 3 4 5 6; do echo "$i" > "$HTML/public/journals/1/upload$i.png"; done
echo code > "$HTML/classes/Core.php"

run() { local rc=0; FAKE_MODE="$1" "$P/scripts/ojs/backup-ojs-db.sh" >"$T/out" 2>&1 || rc=$?; echo "$rc" > "$T/rc"; }
files_daily() { ls "$B"/daily/ojs-files-2*.tar.gz.enc 2>/dev/null | tr "\n" " " | sed "s/ $//"; }
sum() { shasum "$1" | cut -d' ' -f1; }

# 1. A good archive passes, takes its final name, is promoted (Sunday).
run good
[ "$(cat "$T/rc")" = 0 ] || { cat "$T/out"; fail "good archive: script exited $(cat "$T/rc")"; }
GOOD=$(files_daily); [ -n "$GOOD" ] && [ "$(echo "$GOOD" | wc -w | tr -d " ")" = 1 ] || fail "good archive: expected one daily file, got: $GOOD"
GOODSUM=$(sum "$GOOD")
ls "$B"/weekly/ojs-files-weekly-*.tar.gz.enc >/dev/null 2>&1 || fail "good archive was not promoted to weekly"
WEEKLY_BEFORE=$(ls "$B"/weekly/ojs-files-weekly-* | sort | tr '\n' ' ')
grep -q "files backup verified" "$T/out" || fail "no verification line logged"
echo "ok: good archive passes, saved and promoted"

# 1b. The archive holds both roots, and restoring them as docs/setup-guide.md
# says puts each tree back where it came from. The restore needs GNU tar.
openssl enc -aes-256-cbc -d -pbkdf2 -pass file:"$B/.backup-key" -in "$GOOD" | tar tzf - > "$T/members"
grep -qx "public/journals/1/cover.png" "$T/members" || fail "public/ upload missing from the archive"
grep -q "Core.php" "$T/members" && fail "code outside public/ got into the archive"
grep -qx "./journals/1/articles/g1.pdf" "$T/members" || fail "files tree missing from the archive"
if grep -q "GNU tar" <<< "$(tar --version 2>/dev/null)"; then
  mkdir -p "$T/rf" "$T/rh"
  dec() { openssl enc -aes-256-cbc -d -pbkdf2 -pass file:"$B/.backup-key" -in "$GOOD"; }
  dec | tar -xzf - -C "$T/rf" --anchored --exclude=public
  dec | tar -xzf - -C "$T/rh" public
  diff -r "$TREE" "$T/rf" || fail "restored files differ"
  diff -r "$HTML/public" "$T/rh/public" || fail "restored public/ differs"
  echo "ok: both trees restore to their own places"
else
  echo "skip: restore rehearsal needs GNU tar"
fi

bad() {
  local mode="$1" env="$2" want="$3"
  /bin/sleep 1  # a fresh timestamp for the night
  if [ -n "$env" ]; then export "${env?}"; fi
  run "$mode"; [ -z "$env" ] || unset "${env%%=*}"
  [ "$(cat "$T/rc")" != 0 ] || { cat "$T/out"; fail "$mode: script exited 0 (green night)"; }
  grep -q "$want" "$T/out" || { cat "$T/out"; fail "$mode: expected log line '$want'"; }
  [ "$(files_daily)" = "$GOOD" ] || fail "$mode: daily files changed: $(files_daily)"
  [ "$(sum "$GOOD")" = "$GOODSUM" ] || fail "$mode: the previous good copy was altered"
  ls "$B"/daily/*.tmp >/dev/null 2>&1 && fail "$mode: a .tmp was left behind"
  [ "$(ls "$B"/weekly/ojs-files-weekly-* | sort | tr '\n' ' ')" = "$WEEKLY_BEFORE" ] || fail "$mode: weekly dir changed (bad archive promoted)"
  [ "$(ls "$B"/daily/ojs-2*.sql.gz.enc | wc -l | tr -d ' ')" -ge 2 ] || fail "$mode: the rest of the night (DB dump) did not run"
  grep -q "OJS files archive was NOT saved" "$T/out" || fail "$mode: no end-of-night failure line"
  echo "ok: $mode fails the night, previous copy intact, nothing promoted"
}

# With the shrink check off, the archive check alone must still catch these.
bad emptyroot "OJS_BACKUP_SHRINK_PERCENT=0" "not one of them a file"
bad truncated "OJS_BACKUP_SHRINK_PERCENT=0" "could not be decrypted and read back"
bad shrunk "" "under 50% of it"
bad good "FAKE_NO_OJS=1" "OJS container not running"
bad nopublic "OJS_BACKUP_SHRINK_PERCENT=0" "not one file under public/"
mv "$HTML/public" "$HTML/public.away"
bad good "" "/var/www/html/public is missing"
mv "$HTML/public.away" "$HTML/public"
# An empty files tree must not pass on the strength of public/ alone.
bad nofiles "OJS_BACKUP_SHRINK_PERCENT=0" "not one file under ./"
# A rebuilt web folder: a couple of files are back, the uploads are gone. The
# whole archive is barely smaller; only the public/ count shows it.
cp -R "$HTML/public" "$HTML/public.full"; rm "$HTML"/public/journals/1/upload*.png
[ "$(cat "$B/.files-public-count")" = 8 ] || fail "public/ count not saved: $(cat "$B/.files-public-count" 2>&1)"
bad good "" "files under public/ against 8 last time"
[ "$(cat "$B/.files-public-count")" = 8 ] || fail "a rejected archive changed the saved count"

# 5b. Fail closed: a typo in the override, or an empty size, rejects.
/bin/sleep 1
bad good "OJS_BACKUP_SHRINK_PERCENT=off" "is not a whole number"
(
  log() { echo "$*"; }; KEY_FILE=/dev/null
  # shellcheck source=files-archive-check.sh
  source "$HERE/files-archive-check.sh"
  if files_size_ok "" "$B/daily" "ojs-files-2*.tar.gz.enc" 100 x >/dev/null; then exit 1; fi
  if files_size_ok "12ab" "$B/daily" "ojs-files-2*.tar.gz.enc" 100 x >/dev/null; then exit 1; fi
) || fail "an empty or non-numeric size passed files_size_ok"
echo "ok: empty or non-numeric size and a non-numeric override fail closed"

# 5. The override for a real, expected shrink lets a smaller archive through.
/bin/sleep 1
OJS_BACKUP_SHRINK_PERCENT=0 run shrunk
[ "$(cat "$T/rc")" = 0 ] || { cat "$T/out"; fail "override: script exited non-zero"; }
echo "ok: OJS_BACKUP_SHRINK_PERCENT=0 accepts a deliberate shrink"

# 5c. The override accepts the smaller public/ and the count follows it.
/bin/sleep 1
OJS_BACKUP_SHRINK_PERCENT=0 run good
[ "$(cat "$T/rc")" = 0 ] || { cat "$T/out"; fail "public override: script exited non-zero"; }
[ "$(cat "$B/.files-public-count")" = 2 ] || fail "override did not save the new count"
# 5d. No saved count (first run, or the last archive had no public/): passes.
rm "$B/.files-public-count"; rm -rf "$HTML/public"; mv "$HTML/public.full" "$HTML/public"
/bin/sleep 1
run good
[ "$(cat "$T/rc")" = 0 ] || { cat "$T/out"; fail "no saved count: script exited non-zero"; }
[ "$(cat "$B/.files-public-count")" = 8 ] || fail "count not saved after a first run"
echo "ok: public/ count is saved, and a missing count passes"

# 6. No secret in the log.
grep -q "$(cat "$B/.backup-key")" "$T/out" && fail "key appeared in the log"
echo "ALL PASSED"
