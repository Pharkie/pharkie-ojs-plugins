# Setup Guide

Dev environment setup, secrets management, and devcontainer details. For Docker container setup, see [`docker-setup.md`](docker-setup.md). For VPS deployment, see [`vps-deployment.md`](vps-deployment.md).

## Dev environment scripts

- **`scripts/dev/rebuild-dev.sh`** — full grave-and-pave: tears down containers+volumes, rebuilds images, brings up stack, runs setup, runs tests. Devcontainer-only (hardcoded host path for DinD volume mounts). Flags: `--with-sample-data`, `--skip-tests`.
  - **For full dev environment with all content:** run `rebuild-dev.sh --with-sample-data --skip-tests` (seeds ~1400 test WP users + subscriptions), then `sudo bash backfill/html_pipeline/pipe7_import.sh backfill/private/output/* --wipe-articles` (imports all issues with HTML + PDF galleys). The `--wipe-articles` flag wipes existing issues/articles first (users/subscriptions/payments kept).
  - **For quick dev cycle:** `rebuild-dev.sh --with-sample-data` gives 2 sample issues + test users — enough for sync testing without the backfill wait.
- **`scripts/infra/setup.sh`** — unified setup for all environments. Assumes containers are already running. Flags: `--env=dev|staging|prod`, `--with-sample-data`. Sample data is always opt-in (never auto-included).
- **`scripts/infra/setup-dev.sh`** — thin shim, runs `setup.sh --env=dev`. Kept for backwards compatibility.

### Why two scripts?

Docker-in-Docker in the devcontainer requires the host path for `--project-directory` (volume mounts resolve against the host filesystem). `rebuild-dev.sh` is the outer script (tear down + build + setup). `setup.sh --env=dev` is the portable inner script. Staging/prod use plain `docker compose` on the VPS.

### DinD abstraction

`scripts/lib/dc.sh` provides `init_dc` which auto-detects DinD via `HOST_PROJECT_DIR` env var (set in `devcontainer.json` from `${localWorkspaceFolder}`). All scripts source it and use `$DC`. No hardcoded host paths anywhere.

### Devcontainer image (`.devcontainer/Dockerfile`)

The image includes Node.js, PHP CLI, Docker CLI, `gh`, Python + backfill libs (pymupdf, bs4, anthropic…), `ocrmypdf` + tesseract, Playwright system deps (chromium + webkit), SOPS + age, hcloud CLI, Claude Code CLI, and `ggshield` (user-level via `pipx`).

Layers are ordered **heavy → volatile** so small additions don't bust the expensive layers:

- The big apt/pip/npm layers are near the top (playwright deps, ocrmypdf, Claude CLI — minutes to rebuild).
- The **last RUN** is reserved for small/volatile apt packages. When adding a new package (e.g. `git-lfs`), append it to that final RUN, not the big one. Otherwise you invalidate every cached layer above it, turning a <10 s rebuild into a 3 min one.

`postCreateCommand` is kept short on purpose: chown the cache volumes, `npm install` (guarded by `cmp -s package-lock.json node_modules/.package-lock.json` — skipped when nothing changed), `playwright install chromium`, `setup-hooks.sh`, clone private repo. Anything stable should be baked into the image instead.

## Deployment scripts

- **`scripts/infra/init-vps.sh`** — one-time VPS setup (Hetzner): creates server, firewall, SSH config. Run once per server.
- **`scripts/infra/deploy.sh`** — deploys code to a VPS via SSH: git pull, build images, start containers, run setup. Run every time you ship code. Flags: `--host`, `--provision`, `--skip-setup`, `--skip-build`, `--ref`, `--clean`, `--env-file`.
- **`scripts/monitoring/smoke-test.sh`** — lightweight staging/prod health checks via SSH (curl + WP-CLI). Includes backup health checks.
- **`scripts/monitoring/load-test.sh`** — performance tests using `hey` with server resource monitoring.
- **`scripts/ojs/backup-ojs-db.sh`** — runs ON the VPS (via cron at 03:00 UTC). Dumps OJS DB + WP DB + OJS files (the files volume and `/var/www/html/public`) → gzip → AES-256-CBC encrypt → rotate (DB: 7 daily + 4 weekly; files tarball: 1 daily + 1 weekly, the weekly one also in R2). Then calls the off-site step below. Umami's database is not in it: Umami runs in Harbour's `harbour-infra` stack, and Harbour's nightly backup dumps it. The files archive is read back before it takes its final name (`files-archive-check.sh`: decrypt and list end to end, at least one regular file in each of the two trees, not under 50% of the previous archive in size, nor in the number of files under `public/` (kept in `/opt/backups/ojs/.files-public-count`); `OJS_BACKUP_SHRINK_PERCENT=0` for a deliberate shrink). A rejected or skipped files backup, a missing `/var/www/html/public`, or a stopped OJS container, ends the night with exit 1 after everything else has run; the previous good copy stays. Rehearsal: `scripts/ojs/test-backup-files-check.sh`.
- **`scripts/ojs/upload-backup-r2.sh`** — copies the encrypted `*.sql.gz.enc` dumps, plus the weekly files tarball, to Cloudflare R2 and expires old ones. See **Off-site backups** below.
- **`scripts/ojs/install-backup-cron.sh`** — runs ON the VPS. Run as root to install or migrate the cron entry before deploying as `deploy`. `deploy.sh` calls it to check the existing entry using the read-only `sudo crontab -l` permission. If the entry is missing or needs migration when deploying as `deploy`, the check warns and root must complete the installation or migration. The installer writes the 03:00 line into root's crontab: `backup-ojs-db.sh >> /opt/backups/ojs/backup.log 2>&1 && curl -sf <hb> > /dev/null || curl -sf <hb>/fail > /dev/null`, where `<hb>` is the Better Stack heartbeat URL in `BETTERSTACK_HB_OJS_BACKUP` in `/opt/pharkie-ojs-plugins/.env`. The backup's exit status is the whole alarm, so if the variable is unset it installs the line without the ping and prints a WARNING. A crontab that already has the line is left alone, with a WARNING if that line pings nothing.
- **`scripts/infra/pull-ojs-backup.sh`** — runs FROM devcontainer. Pull, list, decrypt backups. Also manages VPS cron (`--install-cron`, `--remove-cron`), which requires a root SSH login.

## Off-site backups

The dumps land on the VPS, and a VPS is one machine. The off-site copy goes to
**Cloudflare R2**, already AES-256-CBC encrypted — R2 holds the ciphertext, the
box holds the key (`/opt/backups/ojs/.backup-key`, plus the password-manager
copy). Neither one alone restores anything.

🛑 **This replaced a Git LFS push, and the reason is a trap worth naming.**
Until 2026-08-29 a GitHub Actions workflow in `Pharkie/sea-ojs-private`
committed each night's dump through Git LFS. The workflow pruned to 30 daily —
but **pruning a file does not free its LFS object**. 156 objects, 11.06 GB,
against a 10 GB account quota, and GitHub's documented way to reclaim it is to
delete the repository, because a history rewrite never touches the object store.
Any backup scheme whose "delete" does not free bytes will do this again. The
remediation for the 11 GB already there is in [`github-lfs-cleanup.md`](github-lfs-cleanup.md).

**LIVE since 2026-08-29.** Bucket `sea-backups`, EU jurisdiction, prefix `ojs/`,
with its own Object Read & Write token (Harbour's is scoped to `harbour` alone
and cannot reach it). First real run verified from the R2 side rather than from
the script's own log: 33 encrypted dumps, 842 MiB — 7 days each of ojs, wp and
umami, plus 4 weeks each of their weekly promotions. Harbour's own dumps land in
the same bucket under `harbour/`, and each side's expiry is scoped to its own
prefix so neither can delete the other's objects.

🛑 **`/opt/pharkie-ojs-plugins/.env` MUST STAY `640 root:deploy`. DO NOT
`chmod 600` IT.** It looks like a file that should be owner-only — it holds every
database password on the box — but the monitoring reads values out of it over
SSH as the `deploy` user, and the group-read bit is what allows that. Removing it
on 2026-08-29 while installing the R2 credentials took **17 of 24 deep checks
from PASS to FAIL** and raised two Better Stack incidents that emailed the
Society, because every affected check reports the symptom as `HTTP 000` — the
estate looks completely down. The real cause appears only inside one failure
string: `[FAIL] WP not responding (HTTP 000 via grep:
/opt/pharkie-ojs-plugins/.env: Permission denied)`.

The box's own hourly cron is NOT affected — it runs locally as root and kept
passing 30/30 throughout, so the box log and the GitHub monitor disagreed, which
is itself the signature of this fault. **Read the existing mode before changing
it**, the same way you would read an existing value before overwriting one.

Configuration lives in the VPS's root-only `/opt/pharkie-ojs-plugins/.env`:

| Variable | Notes |
|---|---|
| `BACKUP_R2_ENABLED` | `true` to switch it on. Anything else = skip, and say so in the log. |
| `BACKUP_R2_ACCOUNT_ID` | Cloudflare account id. |
| `BACKUP_R2_ACCESS_KEY_ID` / `BACKUP_R2_SECRET_ACCESS_KEY` | R2 **Object Read & Write** token for the backups bucket. |
| `BACKUP_R2_BUCKET` | A bucket of its own — **never the app's live bucket**, whose contents Harbour mirrors down onto its uploads volume nightly. Backups landing there would be pulled onto the box and tarred into Harbour's own backup. |
| `BACKUP_R2_JURISDICTION` | `eu` for an EU-jurisdiction bucket. Wrong value = an `AccessDenied` that reads like a bad key. |
| `BACKUP_R2_PREFIX` | Defaults to `ojs`. |

Retention in R2 is by age — 30 days daily, 84 days weekly — matching what the
LFS store held, so changing the storage did not quietly change the recovery
window. Two guards sit on the delete. Expiry is **skipped entirely at or below
14 objects** in a prefix (a night uploads two, ojs and wp, so 14 is a week),
so a month of failed uploads followed by one good run cannot age the whole
store out at once. And **a night deletes at most ten from a prefix**, five
nights' worth.

🛑 **More than ten due turns the night red, and deletes none of them.** The
uploader lists what is past the age first. Over ten, it deletes nothing, skips
`weekly/` if it was `daily/`, and exits 20; `backup-ojs-db.sh` then exits 1
with a line of its own, `ERROR: the R2 expiry was refused`, apart from a failed
copy: that night's dumps did reach R2. The backup heartbeat goes
down. The cause is still there the next night, so every night is red until
someone looks. Look at the box's clock, at `BACKUP_R2_PREFIX`, and at whether
the store was restored with old modification times. A failed count, or any
other failure of the delete, is only a warning: it deletes nothing, and the
next night tries again.

🛑 **rclone's own `--max-delete` cannot be the guard.** Once it is hit, each of
rclone's 8 checkers takes one more object, fails and stops reading, and the
listing then blocks on a full queue for ever: measured with 1.73.2, 26 due
deletes ten and exits 7, and 27 due never exits (v1.75.0's `operations.Delete`
has the same unguarded send). A clock jump puts some 90 objects past the age in
`daily/`, so the 03:00 backup would hang after deleting ten, and the heartbeat
would only go down when no ping arrived. The flag stays on the delete only as a
backstop for a count that went stale in the seconds between; its exit 7 turns
the night red the same way.

🛑 **rclone must be 1.65 or newer, and NOT the one in apt.** Ubuntu 24.04 ships
1.60.1, which cannot talk to R2 reliably: measured on the box, a 200 KB PUT
failed with `AccessDenied` six times out of six, while a hand-signed SigV4 PUT of
the same object with the same key succeeded three times out of three. Install the
upstream binary to `/usr/local/bin` (verify it against the release's
`SHA256SUMS`); the script checks the version and refuses to run on an older one.

**The files tarball (since 9 Dec 2026).** The ~4.3 GB galley tarball
`ojs-files-weekly-*.tar.gz.enc` goes to `weekly/` in R2 each Sunday and expires
there after 84 days with the weekly dumps. The *daily* files tarball
(`ojs-files-*.tar.gz.enc`) stays local-only. Until 9 Dec this had no off-site copy
(the LFS copy never carried it either), so a total loss of the box fell back to
OJS's own files on the journal host. Adam's ruling: "copy to R2, keep 1 local".

- The uploader verifies it by **name and size**, and a miss exits 1: the backup
  heartbeat goes down with `weekly/<name> is not in R2 at its full size`.
- On a verified upload it writes `/opt/backups/ojs/.r2-weekly-files-verified`
  (the tarball's name). `backup-ojs-db.sh` rotates local weekly files tarballs
  down to **1** only when that file names the newest one; otherwise it keeps 2 and
  logs `not verified in R2`. So the only local copy is never deleted before R2 has
  it, and with R2 off nothing changes from the old two-week window.
- Weekly objects per Sunday are now three (ojs, wp, files), 36 across 84 days.
  The floor (14) and the ten-a-night delete cap still hold: steady state ages out
  three a week.
- Cost: about 13 copies sit in R2 at 84 days, ~56 GB, about $0.85 a month at
  $0.015/GB-month (4 copies, ~17 GB, would be about $0.26). R2 egress is free.
- 🛑 **A failed files upload skips the expiry.** The uploader exits 1 before it
  expires anything, so every red night leaves `daily/` and `weekly/` un-expired.
  After about six red nights the age-due count in `daily/` passes the ten-a-night
  cap, and the first good night is then refused (exit 20) until someone purges by
  hand. So fix a red files upload within days, and if the cap has tripped: confirm
  the due objects are genuinely old (`rclone lsf -R --min-age 30d
  R2:<bucket>/ojs/daily/`), delete them with `rclone delete --min-age 30d`, and
  the next night is green. The local weekly tarball is never rotated below two
  while this is going on.
- Local weekly tarballs are copied to `….tmp` and renamed, so a disk-full copy
  cannot leave a short file under its real name. The keep-count decision lives in
  `scripts/ojs/weekly-files-keep.sh`.
- Rehearse the logic without a box: `scripts/ojs/test-upload-backup-r2.sh`.

### Restoring the files

One tarball (`ojs-files-weekly-<stamp>.tar.gz.enc`, or the daily
`ojs-files-<stamp>.tar.gz.enc` on the box) holds two trees:

| In the tarball | Belongs in |
| --- | --- |
| `./…` (galleys, private uploads) | `/var/www/files` |
| `public/…` (uploaded images, covers, site styles, profile pictures) | `/var/www/html/public` |

Extract each to its own place, from `/opt/pharkie-ojs-plugins` with the `ojs`
container running (`$F` is the tarball, `$KEY` the backup key file):

```bash
dc="docker compose -f docker-compose.yml -f docker-compose.staging.yml"
dec() { openssl enc -aes-256-cbc -d -pbkdf2 -pass "file:$KEY" -in "$F"; }
dec | $dc exec -T ojs tar -xzf - -C /var/www/files --anchored --exclude=public
dec | $dc exec -T ojs tar -xzf - -C /var/www/html public
```

The first command leaves `public/` out of the files volume. Files with the same
name are overwritten; others are left alone. Then check that an issue cover and
the journal's logo load. A tarball made before `public/` was added has no
`public/` member, and the second command says `Not found in archive`.

## Secrets management

Private docs and env files live in a **separate private GitHub repo**, cloned into `private/` (which is gitignored in the public repo). The devcontainer `postCreateCommand` auto-clones it on rebuild.

### What's in the private repo

- Markdown docs — plans, setup guides, review findings, checklists (unencrypted, no secrets)
- **`.env.live`** and **`.env.staging`** — SOPS-encrypted (contain all production/staging secrets: DB passwords, API keys, Stripe keys, SMTP creds)
- **`.sops.yaml`** — SOPS config with the age public key
- **`editorial-roles.json`** — OJS editorial team mapping

### How SOPS encryption works

`.env.live` and `.env.staging` are encrypted with [SOPS](https://github.com/getsops/sops) using [age](https://github.com/FiloSottile/age) as the backend. The files are JSON on disk (not plaintext key=value). You cannot `cat` them and read values — you must use `sops` to decrypt.

- **Encryption key**: age keypair. Public key in `private/.sops.yaml`. Private key at `~/.config/sops/age/keys.txt` (bind-mounted from host into devcontainer).
- **SOPS auto-discovers the age key** from `~/.config/sops/age/keys.txt` — no env vars needed.
- **If the age key is missing**, sops commands will fail with `could not decrypt`. The key must exist on the host machine at `~/.config/sops/age/` before the devcontainer is built.
- **macOS path quirk**: when running sops directly on macOS (i.e. *outside* the devcontainer), sops looks in `~/Library/Application Support/sops/age/keys.txt` first and only falls back to `~/.config/sops/age/keys.txt` if `SOPS_AGE_KEY_FILE` is unset. The portable fix is to add `export SOPS_AGE_KEY_FILE="$HOME/.config/sops/age/keys.txt"` to your shell rc — that pins sops to the same path on both platforms. Verify with `age-keygen -y "$SOPS_AGE_KEY_FILE"` — the output must equal the recipient in `private/.sops.yaml`.

### Common operations

```bash
# Read a value from encrypted env file
sops -d private/.env.live | grep OJS_ADMIN_PASSWORD

# Edit secrets interactively (decrypts in $EDITOR, re-encrypts on save)
sops private/.env.live

# Add/update a secret programmatically (4 steps):
#   1. Decrypt to temp file
sops -d private/.env.live > /tmp/.env.live.plain
#   2. Edit the plaintext (append, sed, etc.)
echo 'NEW_VAR=value' >> /tmp/.env.live.plain
#   3. Re-encrypt (input file MUST match .sops.yaml path_regex: .env.live or .env.staging)
cp /tmp/.env.live.plain /tmp/.env.live
sops -e --config private/.sops.yaml --input-type binary --output-type json /tmp/.env.live > /tmp/.env.live.enc
cp /tmp/.env.live.enc private/.env.live
#   4. Verify and clean up
sops -d private/.env.live | grep NEW_VAR
rm /tmp/.env.live*

# Deploy (deploy.sh auto-detects SOPS and decrypts before SCP)
scripts/infra/deploy.sh --host=<your-server> --env-file=.env.live

# Decrypt to a temp file (for manual inspection)
sops -d private/.env.live > /tmp/.env.live
# ... inspect ...
rm /tmp/.env.live

# Commit changes to the private repo (it's a separate git repo!)
cd private && git add -A && git commit -m "Update env" && git push
```

### Important: two git repos

`private/` is its own git repo (cloned from your private GitHub repo). It is NOT part of the public repo. To commit changes to private docs or env files:

```bash
cd private
git add -A && git commit -m "description" && git push
cd /workspaces/pharkie-ojs-plugins  # back to public repo
```

Running `git add` from the public repo root will NOT stage anything inside `private/` — it's gitignored and has its own `.git/`.

### Symlinks

`.env.live` and `.env.staging` at the repo root are **symlinks** to `private/.env.live` and `private/.env.staging`. This lets `deploy.sh --env-file=.env.live` work without knowing about the private repo. The symlinks point to encrypted files — deploy.sh detects SOPS format and auto-decrypts.

### First-time setup (new machine / fresh devcontainer)

If `private/` is missing or `~/.config/sops/age/keys.txt` doesn't exist:

```bash
# 1. Clone private repo (if not auto-cloned by postCreateCommand)
gh repo clone <your-org>/<private-repo> private

# 2. Create symlinks
ln -sf private/.env.live .env.live
ln -sf private/.env.staging .env.staging

# 3. Age key — get from password manager, save to:
mkdir -p ~/.config/sops/age
# Paste the AGE-SECRET-KEY-... line into:
#   ~/.config/sops/age/keys.txt

# 4. Verify
sops -d private/.env.live | head -3
```
