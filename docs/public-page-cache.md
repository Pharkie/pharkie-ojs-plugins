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
in; the page shows full text that is not open to all; the request asked for only
part of the page (below); OJS picked the request for background work (below);
the request used a forged host; the journal has more than one language; or **any institutional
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

## Requests for part of a page

A `Range` request gets a fragment (a 206), which the web server cuts out after
OJS has finished. A fragment must never be kept as the page, so the journal does
not mark a reply to any request with a `Range` header. From Cloudflare's
[documents](https://developers.cloudflare.com/cache/reference/range-requests/):
it answers a range from a whole copy if it has one; if it has none, and Origin
Range Requests is off (the default, and this rule leaves it so), it "may" drop
the header and fetch the whole page. If it passes the header on instead, that
reply is not kept, and the next ordinary request fills the cache.

## Replies OJS sizes itself

While jobs are queued (and, with OJS's web task runner on, about once a
minute; our config turns it off), OJS picks one request to do background work
after the reply. It then declares the page's length and closes
the connection. Taking the token out after that would leave the visitor waiting
for bytes that never come, so the plugin leaves that reply exactly as OJS made
it: cookie and token in place, not marked, not kept.

## How soon a correction shows

**Up to an hour late, unless somebody purges.** That includes an article
withdrawn or put behind the paywall: until then, signed-out visitors may still
be given the old page. If our server is failing, Cloudflare may go on serving a
copy for one further hour. A purge acts at once and is free (up to 5 a minute):

```bash
# One article: its page, its padlocked links, its citations, and the lists it is in. N is its number.
curl -s -X POST "https://api.cloudflare.com/client/v4/zones/$Z/purge_cache" -H "Authorization: Bearer $T" \
  --json '{"prefixes":["journal.existentialanalysis.org.uk/ea/article/view/N","journal.existentialanalysis.org.uk/ea/citationstylelanguage","journal.existentialanalysis.org.uk/ea/issue","journal.existentialanalysis.org.uk/ea/index"]}'

# The whole journal:
#   --json '{"hosts":["journal.existentialanalysis.org.uk"]}'
```

The answer must say `"success": true`. The token needs Zone > Cache Purge.

Purge the article after a correction, a retraction, or its access closing. Purge
the whole journal after publishing or withdrawing an issue, after an OJS or
plugin upgrade, and when archive mode goes on at cut-over.

Purging a single address by URL works only because the rule also matches
Cloudflare's own `PURGE` requests; without that Cloudflare reports success and
removes nothing.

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

**Undo: disable the rule, then purge.** Turning the plugin off is not an undo by
itself: copies already kept go on being served for up to an hour, two if the
server is failing. Once the rule is off, the plugin can stay on or be disabled.
The SEA's own runbook is in Harbour's `docs/journal-page-cache.md` (private).

## Tests

```bash
php plugins/public-page-cache/tests/edge-test.php       # who can be given whose page
php plugins/public-page-cache/tests/mutation-test.php   # takes out each protection in turn; the tests must then fail
```

Those two run the real plugin and the real rule against a stand-in for OJS and a
model of Cloudflare. Then the same questions are asked of a **real OJS**, built
from this repository's image on a throwaway database with the sample issues:

```bash
plugins/public-page-cache/tests/real-ojs.sh             # needs Docker, and no journal stack running
```

It covers signed-out pages, citations and the padlocked link's redirect; a
subscriber, a "remember me" reader and a new registration who each start on a
saved page; requests OJS picks for background work, and page after page for
three and a half minutes; files, sign-in and registration pages, API keys, forged hosts, `Range`
and institutions; and the plugin switched off, or that protection taken out, to show the checks can fail. All
three run in CI (`.github/workflows/public-page-cache.yml`) when any of this
changes, or OJS's image does.

**Not proved here:** Cloudflare's real behaviour. Its documents do not say
outright that this rule's mode accepts the Cloudflare-only header beside
`no-store`; if it does not, nothing is kept and nothing is unsafe.

Cloudflare's documents, read 30 December 2026:
[cache rule settings](https://developers.cloudflare.com/cache/how-to/cache-rules/settings/),
[cookies](https://developers.cloudflare.com/cache/concepts/cache-behavior/),
[the Cloudflare-only header](https://developers.cloudflare.com/cache/concepts/cdn-cache-control/),
[purging](https://developers.cloudflare.com/cache/how-to/purge-cache/),
[tiered cache](https://developers.cloudflare.com/cache/how-to/tiered-cache/).
The free plan allows 10 cache rules.
