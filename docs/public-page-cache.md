# Serving the journal's public pages from Cloudflare

A flood of requests spread over thousands of addresses cannot be stopped by
per-address limits, and OJS builds every page afresh. With this, Cloudflare
answers most repeat requests for public pages itself.

## What changes, for whom

| Visitor | What they get |
|---|---|
| Signed out, first visit (no cookie) | The same page as now, usually from Cloudflare. It can be up to an hour old. It sets no cookie. |
| Has any cookie from the journal (signed in, signed out again, or has opened the sign-in page) | Exactly as now: built by our server, for them |
| Subscriber, buyer, editor | Exactly as now |
| Search engines, Crossref, OAI harvesters | The same pages and addresses. OAI is not cached |

## Why a Cloudflare rule alone would be dangerous

OJS 3.5 starts a session for everybody. **Every page carries a session cookie
and, in its `<head>`, that session's form token** (`<meta name="csrf-token">`).
A "cache everything" rule would keep one visitor's token and give it to
everyone. So the work is split, and each half refuses by itself:

1. **The journal decides** (`plugins/public-page-cache`). For a visitor with no
   cookie and no API key, on a listed page, it takes the token and the cookie
   out and adds `Cloudflare-CDN-Cache-Control: public, max-age=3600`. Cloudflare
   reads that header and does not pass it on. Any other reply is untouched.
   Browsers are still told `no-store`, so nobody sees an old signed-out page
   from their own browser after signing in.
2. **Cloudflare keeps only marked replies**
   ([`cloudflare-rule.json`](../plugins/public-page-cache/cloudflare-rule.json)).
   The rule does not match a request that has any cookie or an API key, so
   those skip saved copies altogether. Its mode is "use the cache-control
   header if present, bypass cache if not", and in that mode Cloudflare refuses
   to keep a reply that sets a cookie. **Never change it to a fixed lifetime:**
   Cloudflare then strips the cookie and keeps whatever it is given.

"Any cookie", not "the session cookie", because OJS's "remember me" cookie signs
a reader in by itself.

The journal also refuses to mark a reply when: it is not a plain 200 (or the
one redirect below); the page is incomplete; the token or session id is still
anywhere in it; another plugin set a cookie; the visitor turned out to be signed
in; the page shows full text that is not open to all; the request used a forged
host; the journal has more than one language; or **any institutional
subscription exists**, since those let readers in by network address, with no
cookie to tell them apart. Adding one turns this off by itself.

## Which pages

| Kept, for an hour | Not kept |
|---|---|
| `/ea/index`, `/ea/issue/archive`, `/ea/issue/view/N` | sign-in, registration, account, payment, search, about pages |
| `/ea/article/view/N` (with full text only where it is open access) | **every file: PDF, full-text and XML, open access included** |
| citations: `/ea/citationstylelanguage/…` | anything with a query string (citations aside), old versions |
| a padlocked link's "sign in first" redirect, `/ea/article/view/N/N` | `/index.php/…`, so an uptime monitor can use it to test the server itself |

Open-access files could be kept in principle. They are left out because a
mistake there would publish a subscriber's PDF, and that was not provable here.

## How soon a correction shows

Within an hour with nobody doing anything. At once after a purge, which is free:

```bash
curl -s -X POST "https://api.cloudflare.com/client/v4/zones/$Z/purge_cache" -H "Authorization: Bearer $T" \
  --json '{"hosts":["journal.existentialanalysis.org.uk"]}'      # needs Zone > Cache Purge
```

Purge after publishing an issue, a correction or a retraction, after an OJS or
plugin upgrade, when an article stops being open access, and when archive mode
goes on at cut-over. If our server is failing, Cloudflare may go on serving a
copy for one further hour.

## Statistics and monitoring

- **Readership (Umami, and Harbour's import of it): unchanged.** It is counted
  by the reader's browser, and saved pages carry the same script.
- **OJS's own statistics go down**, since OJS never sees a request Cloudflare
  answers. Harbour already ignores them as mostly crawlers. File downloads are
  still counted.
- **The web server's log no longer lists those requests.** Sign-in, API, file
  and odd addresses still all reach it.

## Turning it on

1. Run `plugins/public-page-cache/install.sql` against the journal's database and
   flush OJS's cache, as for [Archive Mode](../plugins/archive-mode/README.md).
   Until Cloudflare has its rule, nothing is kept.
2. Check that a page fetched with no cookie has no `Set-Cookie` and no
   `csrf-token`, and that the same page fetched with `Cookie: OJSSID=x` has both.
3. Add `cloudflare-rule.json` (with your own host and journal path) to the zone's
   cache rules. The second fetch of a page should say `cf-cache-status: HIT`, and
   never when a cookie is sent.

Undo: disable the rule and purge. The plugin can stay on or be disabled in OJS.
The SEA's own runbook is in Harbour's `docs/journal-page-cache.md` (private).

## Tests

```bash
php plugins/public-page-cache/tests/edge-test.php       # who can be given whose page
php plugins/public-page-cache/tests/mutation-test.php   # takes out each protection in turn; the tests must then fail
```

They run the real plugin and the real rule. OJS is a stand-in that copies the
order OJS 3.5.0-7 sends things in, read from its source, and Cloudflare is a
model written from its documents. **Not proved here:** the plugin inside a real
OJS under Apache, and Cloudflare's real behaviour. Run it on a real OJS before relying on it.

Cloudflare's documents, read 30 December 2026:
[cache rule settings](https://developers.cloudflare.com/cache/how-to/cache-rules/settings/),
[cookies](https://developers.cloudflare.com/cache/concepts/cache-behavior/),
[the Cloudflare-only header](https://developers.cloudflare.com/cache/concepts/cdn-cache-control/),
[purging](https://developers.cloudflare.com/cache/how-to/purge-cache/),
[tiered cache](https://developers.cloudflare.com/cache/how-to/tiered-cache/).
The free plan allows 10 cache rules.
