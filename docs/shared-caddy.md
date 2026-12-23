# Shared Caddy — one box, several projects

The server runs several independent projects (each its own Docker Compose stack) behind a **single Caddy** reverse proxy. To let projects — and different Claude sessions — add or change their own routing without treading on each other, Caddy uses a **drop-in snippet directory** instead of one shared Caddyfile.

## How it works

- **The shared Caddy is not part of this repo.** On the SEA box it runs in Harbour's `harbour-infra` compose stack (`deploy/docker-compose.infra.yml` and `deploy/Caddyfile` in `Pharkie/sea-harbour-private`, at `/opt/harbour/infra` on the box), which runs Umami too. This repo supplies only its own vhost snippets.

- Its Caddyfile is a stable one-liner:
  ```
  import /etc/caddy/conf.d/*.caddy
  ```
  **Nobody edits it to add a vhost.** Each project's routing lives in its own snippet, so no project's change touches a file another project depends on.

- Each project owns exactly one file: `/etc/caddy/conf.d/<project>.caddy` (bind-mounted from `/opt/caddy-conf.d` on the host). One file per project → no shared file, no merge collisions, unambiguous ownership.

- Caddy runs with `--watch`, so dropping in or editing a snippet **auto-reloads** — no container restart, no downtime for the other vhosts.

- All app containers share one Docker network (`sea-net`), so Caddy reaches each app by its service name (e.g. `reverse_proxy ojs:80`).

## Adding or changing a vhost (any project)

1. Write your site block to `/opt/caddy-conf.d/<your-project>.caddy` on the host. A snippet is a normal Caddy site block:
   ```
   your.domain.example {
       header { ... }
       reverse_proxy your-app-container:PORT
   }
   ```
2. That's it — `--watch` reloads within a second. Verify with `docker compose -f … logs caddy` and `curl -I https://your.domain.example`.
3. **Version-control your snippet in your own repo** and sync it to `/opt/caddy-conf.d` on deploy (see below). Don't rely on the file existing only on the box.

## Rules that keep the peace

- **Never edit another project's snippet**, and never edit the shared `Caddyfile`.
- **Never hand-edit routing directly on the box** as an untracked change — it silently diverges from git and blocks the next pull. Track your snippet in your repo.
- **One domain per project.** If two projects need the same hostname, that's a design conversation, not a file edit.
- Your app container must be attached to the shared `sea-net` network and reachable by a stable name.

## File ownership in the drop-in dir

The drop-in directory `/opt/caddy-conf.d/` and its snippets are normally `root:root`, but **a project may own its own snippet file under a non-root user** so that project's deploy pipeline (which typically runs as an unprivileged deploy user) can update it in place — without being handed write access to the whole directory. Ownership is therefore **per-file**, not per-directory.

**Consequence for re-provisioning:** if anything ever recreates the drop-in directory or rewrites the snippet files as root (e.g. a fresh box setup, or a `cp … && chown root:root` sweep), it must **restore each snippet's intended per-file ownership afterwards** — never blanket-`chown root:root` the directory. Overwriting a project's file ownership will break that project's next deploy at its snippet-sync step.

> Deployment-specific ownership details for this project's server (which snippets are non-root-owned, and the exact ownership to restore) are kept out of this public doc — see the private ops notes.

## This repo's snippets

`pharkie-ojs-plugins` has two snippets, version-controlled in `docker/caddy/conf.d/`: `ojs.caddy`, the journal's, and `wp.caddy`, for the WordPress test rig on a server that runs it (profile `wp-rig`). (`umami.caddy` is Harbour's, with Umami.) The SEA box runs no rig, so it takes `ojs.caddy` alone. They're copied to `/opt/caddy-conf.d/` by hand; `deploy.sh` does not copy them:

```bash
sudo mkdir -p /opt/caddy-conf.d
sudo cp docker/caddy/conf.d/ojs.caddy /opt/caddy-conf.d/
```

Never copy `wp.caddy` to a box without the rig: its vhost needs `CADDY_WP_*` in the shared Caddy's environment, and Caddy would also try to get a certificate for it. Copying by name doesn't touch other projects' files. If you ever re-provision the directory itself (create it, or reset ownership across it), see [File ownership in the drop-in dir](#file-ownership-in-the-drop-in-dir) — other projects' snippets may be non-root-owned and must keep their ownership.

`ojs.caddy` imports two snippets it does not define. `journal_sync_api_lock` limits the journal's member-sync API to the WordPress server, and the shared Caddyfile defines it; on a box without one, define it empty (`(journal_sync_api_lock) {`, newline, `}`), which leaves the API guarded by the OJS plugin alone. The other is `cloudflare_origin_only` (the journal's record is behind Cloudflare's proxy; the snippet answers 403 to a request that skipped it), because the Caddyfile that trusts Cloudflare's ranges defines it once for every proxied vhost on the box (the matcher, and the `order respond first` it needs, are in that Caddyfile, not here). A fresh box must define it too, empty if no Cloudflare is in front, or Caddy refuses the config. The shared Caddyfile with both snippets must be on the box before `ojs.caddy`, and a Caddy that lacks either refuses the config. See [vps-deployment.md](vps-deployment.md#adding-ssl-production).

Env-var placeholders in a snippet (e.g. `{$CADDY_OJS_DOMAIN}`) are substituted from the **shared Caddy container's** environment, not from this repo's `.env`. On the SEA box that is `/opt/harbour/infra/.env.infra`, passed in by `harbour-infra`'s compose file, so a changed domain or WordPress basic-auth hash is set there and Caddy recreated from there. A Caddy started without `CADDY_OJS_DOMAIN` loses the journal's vhost.
