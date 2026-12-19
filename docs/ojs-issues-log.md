# OJS Issues Log

Problems encountered with OJS during this project. Evidence for the Janeway backup evaluation.

Issues marked **[reported]** were filed upstream. Others were found by other users — the same problems were encountered independently.

## Summary

| # | Issue | Status | Action |
|---|-------|--------|--------|
| 1 | ROR dataset crash during install | Fixed in 3.5.0-3 | None |
| 2 | Docker CLI install broken for 3.5 | PR submitted | Follow up on pkp/containers#28 |
| 3 | Failed install leaves corrupt state | Design issue | Report issue only |
| 4 | Native XML import fails on own export | Confirmed bug | **Submit PR** (pkp/pkp-lib) |
| 5 | No subscription REST API | Known gap | Report issue only |
| 6 | User creation API unconfirmed | Known gap | Comment on pkp/pkp-lib#4952 |
| 7 | Docker image doesn't enable pdftotext | By-design per maintainer | Docs PR or env-var PR |
| 8 | PHPStan cannot fully analyse plugins | Architectural limitation | None |
| 9 | No ARM64 Docker image | Confirmed | Report issue on pkp/docker-ojs |
| 10 | "Editorial Team" → "Editorial Masthead" | Deliberate 3.5 change | None |
| 11 | Serialized plugin cache blocks sidebar | Expected cache behaviour | None |
| 12 | Manager/Editor share role_id | By-design | None |
| 13 | API/DB field names ≠ UI labels | Cosmetic | Report issue only |
| 14 | Empty "References" section renders | Fixed upstream | None (backported to stable-3_5_0) |
| 15 | `$hasAccess` false for admins | Confirmed bug, unreported | **Submit PR** (pkp/ojs) |
| 16 | Payment settings shows all plugin fields | By-design | None |
| 17 | Manual Payment plugin has no approval UI | Known gap (6 years) | Report 500 bug (#11121) |
| 18 | PayPal sandbox rejects UK accounts | Third-party issue | None (switched to Stripe) |
| 19 | MathML XSD 403 during Crossref deposit | Confirmed | Report issue |
| 20 | Crossref deposit doesn't persist errors | Confirmed bug | Report issue |
| 21 | `--stop-when-empty` flag silently ignored | Confirmed bug (parsing) | **Submit PR** (pkp/pkp-lib) |
| 22 | `runScheduledTasks.php` Fatal in CLI | Plausible, needs repro | Report issue |
| 23 | Native XML import — no idempotent update | By-design | None |
| 24 | Scheduler `flock()` crash on cache lock | OJS bug | Excluded from monitoring |
| 25 | `rebuildSearchIndex.php` queues jobs only | By-design | Always drain queue after rebuild |
| 26 | `recommendBySimilarity` pathologises on narrow corpora | Plugin design | Disabled, replaced with `smarterSimilarArticles` |
| 27 | `Core::cleanFileVar()` TypeError on non-UTF-8 request paths | OJS bug | Filtered from monitoring greps |
| 28 | `IssueHandler::initialize()` fatal on malformed issue/galley URLs | OJS bug | Filtered from monitoring greps |
| 29 | Plugin grid 500s when `versions` table has stale duplicate row | Self-inflicted | Recovery SQL; hardcoded INSERT removed from setup-ojs.sh |
| 30 | No email delivered — 3.3-style SMTP toggle ignored by 3.5 | Config | `default = smtp`; real site contact address |
| 31 | Legacy WP phpass (`$P$`) hashes unverifiable — members locked out | Fixed | phpass port in hasher + lazy bcrypt rehash |
| 32 | assign-roles.sh email mismatch created orphan editorial accounts | Config | Roles moved to synced accounts; emails corrected |
| 33 | Unpublishing an issue de-indexes all its articles from search | By-design | Republish + full index rebuild + drain |
| 34 | `jobs.php total` counts all queues; `run` drains only the default | CLI quirk | Workers exit on run's empty-queue message |
| 35 | Root-owned article files break editorial uploads/deletes | Self-inflicted | pipe7 chowns files+cache to www-data after import |
| 36 | Galley upload replaces the live file instantly; Cancel doesn't revert | UX design flaw | Recovery via `submission_file_revisions`; editor guidance |
| 37 | Issue PDF galleys duplicate article content; article fixes miss them | Gotcha | Replace every on-disk copy of the issue PDF too |
| 38 | pipe4b cache hits reused stale ref_id — DOI on wrong reference | Tooling bug | Cache rows re-stamped with current ref_id |
| 39 | Two heavy jobs running together took the server down | Ops | Run imports and deployments one at a time |
| 40 | Running pipe4 alone moved citations between articles | Tooling bug | Run pipe3 before pipe4 and check counts per article |
| 41 | Sessions and search indexes pushed the database past 2 GB | Ops | Removed old anonymous sessions and rebuilt both tables |
| 42 | Author name changes left stale copies and exposed remote tooling faults | Gotcha | Fixed path and copy handling and documented the remaining steps |
| 43 | Every secret lives in a web-root file guarded by one comment line | By design (PKP) | None upstream; guarded here (#48) |

## Install bugs

### 1. OJS 3.5.0-2: ROR dataset crash during install [fixed]

The web installer crashes with `ValueError: Path cannot be empty` in `UpdateRorRegistryDataset.php`. A logic bug (`empty($pathCsv || ...)` instead of `empty($pathCsv) || ...`) lets an empty CSV path through to `fopen('', 'r')`. Fresh install is impossible on 3.5.0-2.

The primary root cause was that the ROR dataset on Zenodo changed its filename convention — the CSV filename filter `ror-data_schema_v2.csv` no longer matched the new files named `ror-data.csv`, so `$pathCsv` came back empty. The `empty()` precedence bug was a secondary issue that masked the file-existence check.

- **Reported by others:** [pkp/pkp-lib#12144](https://github.com/pkp/pkp-lib/issues/12144)
- **Fixed in:** OJS 3.5.0.3 / Docker tag `3_5_0-3` (PRs: pkp/pkp-lib#12146 for 3.5 branch, pkp/pkp-lib#12145 for main, merged 2025-12-17)

### 2. Docker CLI install script broken for OJS 3.5 [pr-submitted]

The `pkp-cli-install` script (used when `OJS_CLI_INSTALL=1`) fails silently on 3.5.x. Multiple bugs: missing required `timeZone` field (new in 3.5), no session cookie (OJS 3.5 rejects the POST without one), wrong locale codes (`en_US` → `en`), wrong DB driver (`mysql` → `mysqli`), and timing issues (script runs before Apache starts).

- **Reported:** [pkp/containers#26](https://github.com/pkp/containers/issues/26)
- **PR submitted:** [pkp/containers#28](https://github.com/pkp/containers/pull/28) — maintainer (marcbria) engaged positively, confirmed human testing. May need a follow-up ping if no review activity.

### 3. Failed install leaves database and config in corrupt state [design-issue]

If the install crashes partway through (e.g. due to bug #1), OJS sets `installed = On` in config and creates partial database tables. On next visit it tries to use the half-built database and 500s. Recovery requires three separate resets: database wipe, config flag reset, AND volume deletion. There's no self-healing or install rollback.

A proper fix would require wrapping the entire install in a database transaction and only writing `installed = On` after successful completion. Complicated by MySQL auto-committing DDL statements and non-DB side effects (file creation, ROR download).

- **Not reported upstream** — general design issue, not a single fixable bug.

## Import/Export bugs

### 4. Native XML import fails on own export [pr-candidate]

Exporting issues from one OJS 3.5 instance and importing to another fails with:

> SQLSTATE[23000]: Integrity constraint violation: 1452 Cannot add or update a child row: a foreign key constraint fails (`ojs`.`submission_files`, CONSTRAINT `submission_files_source_submission_file_id_foreign`...)

The exporter writes `source_submission_file_id` references to IDs that don't exist yet in the target database. The importer doesn't resolve the ordering. This is OJS exporting data that OJS can't import.

The codebase already has ID-remapping infrastructure (`$deployment->getSubmissionFileDBId()`) used for dependent files, but `source_submission_file_id` was never wired into it. The fix is to defer setting `source_submission_file_id` until after all submission files are created, then remap using the existing old-to-new mapping. Single file change: `NativeXmlSubmissionFileFilter.php`.

- **Reported:** [pkp/pkp-lib#12276](https://github.com/pkp/pkp-lib/issues/12276) — open, not yet triaged by PKP.
- **Workaround:** Strip `source_submission_file_id` references from the XML before importing. Loses some file linkage but metadata imports fine.

### 23. Native XML import always creates new IDs — no idempotent import/update [by-design]

OJS's Native Import Export Plugin always creates new database rows for imported issues, articles, submissions, and galleys. There is no "update existing" mode — reimporting the same XML creates duplicates with new IDs. This means:

- Article URLs change (new `submission_id`)
- DOIs must be re-deposited (new IDs → new URL mappings)
- Completed payments and subscription access break (reference old IDs)
- Search index must be fully rebuilt

The `<id type="internal" advice="ignore">` attribute in the XML is the only ID-related hint, and OJS ignores it (as the attribute says). There is no `advice="update"` for submissions or issues.

A prior PR attempt ([pkp/pkp-lib#5331](https://github.com/pkp/pkp-lib/pull/5331), 2019, stalled) revealed that the update path triggers destructive behaviour in the DAO layer — submissions getting deleted mid-update. Related upstream issues: [pkp/pkp-lib#5132](https://github.com/pkp/pkp-lib/issues/5132), [pkp/pkp-lib#7898](https://github.com/pkp/pkp-lib/issues/7898).

- **Not reported upstream** — appears to be by-design. The importer is built for one-time migration, not iterative sync.
- **Workaround:** `backfill/html_pipeline/pipe9_issue_galleys.sh` inserts issue galleys directly via SQL + file copy, bypassing the XML importer entirely. For article-level fixes, edit the database directly.

## API gaps

### 5. No subscription REST API [known-gap]

OJS has no REST endpoints for subscription CRUD. This is why a custom plugin was needed (`wpojs-subscription-api`). See `docs/ojs-sync-plugin-api.md`.

A `ROLE_ID_SUBSCRIPTION_MANAGER` constant exists (value 2097152) and a "Subscription Manager" user group is defined in `registry/userGroups.xml`, but there is no API surface for subscription operations.

- **Not reported upstream** — known long-standing gap, not a bug. The REST API meta-issue [pkp/pkp-lib#1503](https://github.com/pkp/pkp-lib/issues/1503) is closed without covering subscriptions.

### 6. User creation API unconfirmed [known-gap]

The Swagger spec shows read-only user endpoints plus one PUT route (`/users/{userId}/endRole/{userGroupId}`). Creating users programmatically requires either the custom plugin or direct DB access. OJS 3.5 replaced direct user creation with an invitation workflow (UI-only, not API-exposed).

- **Upstream issue:** [pkp/pkp-lib#4952](https://github.com/pkp/pkp-lib/issues/4952) — "Extend User API functionality", open since 2019.
- **Not reported upstream** — known limitation. PKP's direction is toward the invitation workflow.

## Configuration gaps

### 7. Docker image installs pdftotext but doesn't enable it [by-design]

The `pkpofficial/ojs:3_5_0-3` Docker image installs `poppler-utils` (which provides `pdftotext`), but the default config has all search indexing helpers commented out. PDF files import successfully but are never full-text indexed. The only indication is a `Skipped indexation: No suitable parser` log message during import — easy to miss.

The fix is adding the `[search]` section with the `index[application/pdf]` line pointing to `pdftotext`. OJS's own `config.TEMPLATE.inc.php` has this as a commented-out example, but the Docker image doesn't uncomment it despite installing the binary.

- **Reported:** [pkp/containers#27](https://github.com/pkp/containers/issues/27) — maintainer (marcbria) responded this is by design: "The idea behind the images is offering the necessary stack to let users enable the feature they like." Suggested a documentation PR or environment variable toggle.
- **Impact:** Search won't find content within PDFs until config is fixed
- **Workaround:** Add to `config.inc.php`:
  ```ini
  [search]
  index[application/pdf] = "/usr/bin/pdftotext -enc UTF-8 -nopgbrk %s - | /usr/bin/tr '[:cntrl:]' ' '"
  ```

## Static analysis

### 8. PHPStan cannot fully analyse OJS plugins [architectural]

OJS uses a non-standard autoloader (`PKP\core\PKPContainer` + runtime classmap) that PHPStan can't resolve without booting the full application. Running PHPStan on the `wpojs-subscription-api` plugin produces ~70 false positives:

- **`Response::HTTP_*` constants** (~40): `Illuminate\Http\Response` extends Symfony's `Response` which defines these. PHPStan can't find them because the Symfony package lives inside `laravel/framework/src/Illuminate` rather than as a standalone vendor package.
- **DAO magic methods** (~15): `IndividualSubscriptionDAO::updateObject()`, `getByUserIdForJournal()`, etc. exist via OJS's `__call` delegation but aren't visible to static analysis.
- **Unscanned classes** (~10): `AccessKeyManager`, `APIRouter::registerPluginApiControllers()` — exist at runtime but live in directories PHPStan doesn't scan.
- **Intentional `method_exists()` checks** (~5): The `/preflight` endpoint deliberately checks whether OJS methods exist for version compatibility. PHPStan correctly notes they always return true on 3.5 — that's the point.

**One real bug found:** `authorize()` method on `WpojsApiController` shadowed `PKPBaseController::authorize()` with a different signature. Renamed to `checkAuth()`.

PKP does not use PHPStan in their CI. A more feasible contribution than a code fix would be a standalone `phpstan-pkp` extension package (similar to [phpstan-wordpress](https://github.com/szepeviktor/phpstan-wordpress)) providing stub files and classmap configuration.

- **Not reported upstream** — OJS architectural limitation, not a fixable bug.

**How to run:** Download `phpstan.phar` into the OJS container (no Composer available), point at the OJS autoloader, and provide a bootstrap file defining `PKP_STRICT_MODE`:

```bash
docker compose exec ojs bash -c "
  curl -sL https://github.com/phpstan/phpstan/releases/latest/download/phpstan.phar -o /tmp/phpstan.phar
  echo '<?php define(\"PKP_STRICT_MODE\", false);' > /tmp/phpstan-bootstrap.php
  cat > /tmp/phpstan.neon << 'NEON'
parameters:
    bootstrapFiles:
        - /tmp/phpstan-bootstrap.php
    level: 5
    paths:
        - /var/www/html/plugins/generic/wpojsSubscriptionApi
    scanDirectories:
        - /var/www/html/lib/pkp/classes
        - /var/www/html/classes
        - /var/www/html/lib/pkp/lib/vendor/laravel/framework/src/Illuminate
    scanFiles:
        - /var/www/html/lib/pkp/includes/functions.php
NEON
  php /tmp/phpstan.phar analyse --configuration=/tmp/phpstan.neon --no-progress --memory-limit=1G
"
```

## Docker / platform

### 9. No ARM64 Docker image — Mac development requires Rosetta emulation [confirmed]

The official `pkpofficial/ojs` images are amd64-only. PKP's CI (`pkp/containers`) uses plain `docker build` with no `buildx` or `--platform` flags. No upstream issues have been filed requesting ARM64 support. The upstream README mentions exploratory ARM64 work in GitLab pipelines with "promising preliminary results" but no shipped images.

On Apple Silicon Macs, Docker Desktop runs the image under Rosetta emulation at ~3–5x slower than native. This is mostly fine for browsing OJS, but bulk API operations (e.g. creating 684 users during sync) overwhelm the emulated container — requests time out with 500 errors even though the DB writes succeed. Load-based backpressure on the OJS side now handles this automatically: OJS self-monitors response times and returns 429 with `Retry-After` when under pressure, and WP's adaptive throttling backs off accordingly.

Adding `--platform linux/amd64,linux/arm64` to the Docker build pipeline is a well-understood change. The main risk is ensuring all Alpine packages and PHP extensions compile on ARM64, but Alpine has good ARM64 support and OJS is pure PHP with no arch-specific binaries.

- **Not reported upstream** — no ARM64 issues filed on `pkp/containers`.
- **Workaround:** OJS load-based backpressure handles this automatically. No manual `--delay` needed.

## Caching

### 11. Serialized plugin cache (`cache/HTML/*.ser`) prevents new sidebar blocks from appearing [expected]

After adding a new custom block via direct DB inserts (Custom Block Manager plugin), the block doesn't render in the sidebar until `cache/HTML/*.ser` files are deleted. Clearing `t_compile/` and `opcache/` alone is insufficient — OJS serializes plugin settings into `cache/HTML/` and serves from that cache until it's manually purged.

This is not a bug per se — it's expected cache behaviour — but it's a trap when provisioning via setup scripts. A full `find cache/ -type f -delete` is needed after any plugin setting changes.

- **Not reported upstream** — expected behaviour, easy to miss.
- **Workaround:** Delete all cache files after setup, which `setup-ojs.sh` already does.

## Breaking changes in 3.5

### 10. "Editorial Team" renamed to "Editorial Masthead" [by-design]

OJS 3.5 renamed the Editorial Team page to Editorial Masthead. This affects the route (`/about/editorialTeam` → `/about/editorialMasthead`), the page title locale key (`common.editorialMasthead`), and the nav menu item type (`NMI_TYPE_MASTHEAD`). The new page auto-populates from assigned editorial roles rather than being manually edited — there's no longer a free-text field for the editorial team list.

This is a deliberate change: "masthead" is the traditional publishing term. PKP is still iterating on it.

- **Upstream:** [pkp/pkp-lib#9271](https://github.com/pkp/pkp-lib/issues/9271) (Masthead Management, closed), [pkp/pkp-lib#10200](https://github.com/pkp/pkp-lib/issues/10200) (Remove editorialTeam.tpl, closed), [pkp/pkp-lib#11800](https://github.com/pkp/pkp-lib/issues/11800) (edit user masthead settings, open), [pkp/pkp-lib#11805](https://github.com/pkp/pkp-lib/issues/11805) (unchecking masthead checkboxes, closed).
- **Impact:** Nav menu item needs updating from "Editorial Team" to "Editorial Masthead". The editorial team content is now driven by OJS role assignments rather than a static page — ensure editorial board members are assigned appropriate roles in OJS.
- **Fixed in:** `setup-ojs.sh` sets the nav label to "Editorial Masthead".

## Role model

### 12. "Journal manager" and "Journal editor" share the same role_id [by-design]

Both `Journal manager` (user_group_id 2) and `Journal editor` (user_group_id 3) map to `role_id = 16` in the `user_groups` table. They are functionally the same permission level — the distinction is purely a workflow label. There is no role hierarchy; manager does not supersede editor. A user assigned to both gains nothing over having just one.

This makes role planning confusing: you'd expect manager > editor > section editor, but the first two are identical under the hood. OJS uses `user_group_id` for UI filtering (who sees what dashboard tabs) but `role_id` for actual permission checks.

PKP addressed the differentiation need via [pkp/pkp-lib#5504](https://github.com/pkp/pkp-lib/issues/5504) (merged), which added a "Permit changes to Settings" toggle to distinguish manager-level roles without changing role_id.

- **Not reported upstream** — by-design OJS architecture, unlikely to change.

### 13. API/DB field names don't match UI labels [cosmetic]

Several OJS settings use different names in the API/database versus the admin UI:

| UI label | API/DB field | Notes |
|---|---|---|
| Journal Initials | `acronym` | Locale-aware (`{en: "EA"}`) |
| Journal Abbreviation | `abbreviation` | Locale-aware (`{en: "Existential Analysis"}`) |

Verified in source: `PKPMastheadForm.php` defines a field with key `'acronym'` but labels it with locale key `manager.setup.contextInitials` (rendered as "Journal Initials" in the UI).

- **Not reported upstream** — cosmetic inconsistency, unlikely to change. A locale string change PR risks being seen as churn, and renaming the DB field would be a breaking change.

## Template / UI bugs

### 14. Empty "References" section renders on every article page (OJS 3.5) [fixed]

The article details template (`article_details.tpl`) has `{if $parsedCitations || (string) $publication->getData('citationsRaw')}` to conditionally show the References section. In OJS 3.5, `$parsedCitations` is always set to a `LazyCollection` object (from `CitationDAO::getByPublicationId()`), which is truthy in Smarty even when empty. Similarly, `citationsRaw` is now a `Stringable` proxy object, also truthy. The `$parsedCitations` check short-circuits, so the `(string)` cast on citationsRaw never runs.

Result: every article renders an empty `<section class="item references">` with just the "References" heading and no content — even when no citations exist.

Root cause: `Publication\DAO.php` line 180 (`$citations = $citationDao->getByPublicationId(...)`) returns a Collection object, not a plain array. The Smarty template predates the Laravel migration and assumes falsy-when-empty.

- **Known issue:** [pkp/pkp-lib#12184](https://github.com/pkp/pkp-lib/issues/12184), fixed in [pkp/ojs#5249](https://github.com/pkp/ojs/pull/5249) (merged 2026-01-06, `stable-3_5_0` branch). Fix: `{if count($parsedCitations)}` instead of `{if $parsedCitations}`. Backported to `stable-3_5_0` — available in next 3.5.x point release.
- **Workaround:** JS in inline HTML galley plugin hides the section when `.value` has no text content.

### 16. Payment settings page shows all plugins' fields regardless of selection [by-design]

The Distribution Settings → Payments page renders every installed payment plugin's configuration fields (PayPal, Manual Payment, Stripe) in a single long form, regardless of which plugin is selected in the "Payment Plugins" dropdown. There's no show/hide logic — all fields are always visible, making the page confusing and error-prone.

This is OJS core behaviour: `PKPPaymentSettingsForm` fires a `Form::config::before` hook that each payment plugin uses to append its fields. The form has no mechanism to conditionally show only the selected plugin's fields.

- **Not reported upstream** — by-design architecture, not a bug.
- **Impact:** Admin UX confusion. Three sets of payment credentials visible at once.
- **Workaround:** None applied. The page is visited once to configure keys and then rarely again.

## Access control

### 15. `$hasAccess` template variable is false for site admins and journal managers [pr-candidate]

OJS's `ArticleHandler` computes the `hasAccess` template variable based on subscription/purchase/open-access status only. Site admins (`ROLE_ID_SITE_ADMIN`) and journal managers (`ROLE_ID_MANAGER`) get `hasAccess=false` on paywalled articles, even though they have full editorial access. This means any template or plugin relying on `$hasAccess` to gate content will incorrectly hide it from admin users.

The root cause is in `ArticleHandler::view()` — it checks `IssueAction::subscribedUser()` and `IssueAction::purchasedArticle()` but doesn't check editorial roles. No existing upstream issue found.

The fix is a small addition to `pages/article/ArticleHandler.php` in `pkp/ojs`: add a role check for `ROLE_ID_SITE_ADMIN` and `ROLE_ID_MANAGER` to the `$hasAccess` assignment.

- **Not reported upstream** — design issue in access logic, affects any paywalled journal.
- **Workaround:** Inline HTML galley plugin checks `userRoles` template var for `ROLE_ID_SITE_ADMIN` / `ROLE_ID_MANAGER` and overrides `$hasAccess` for those users.

## Crossref / DOI

### 19. MathML XSD 403 during Crossref deposit [confirmed]

OJS's `XMLTypeDescription.php` (line 141) calls `DOMDocument::schemaValidate()` against `http://www.w3.org/Math/XMLSchema/mathml3/mathml3.xsd` during Crossref XML generation. W3C now returns HTTP 403 for automated schema requests (they've long asked tools to use local copies rather than hitting their servers — [announced Dec 2022](https://www.w3.org/blog/2022/12/w3c-xml-related-schema-and-dtd-files-now-hosted-by-github-pages/)).

The MathML URL is not hardcoded in OJS — it's imported transitively from the Crossref XSD. The Crossref plugin's `filterConfig.xml` declares `outputType="xml::schema(https://www.crossref.org/schemas/crossref5.4.0.xsd)"`, and PHP's XML validation recursively fetches all `<xs:import>` schemas including MathML3.

The warning fires on every `DepositSubmission` job:

```
PHP Warning: DOMDocument::schemaValidate(http://www.w3.org/Math/XMLSchema/mathml3/mathml3.xsd):
Failed to open stream: HTTP request failed! HTTP/1.1 403 Forbidden
in /var/www/html/lib/pkp/classes/xslt/XMLTypeDescription.php on line 141
```

Jobs still process successfully — the schema validation fails but `schemaValidate()` returns false, and OJS continues. The warning is cosmetic noise.

- **Not reported upstream** — W3C policy change. Related closed issues (#3391, #1955) addressed different root causes (proxy, `allow_url_fopen`). [PKP Forum thread](https://forum.pkp.sfu.ca/t/php-warning-domdocument-schemavalidate-http-www-w3-org-math-xmlschema-mathml3-mathml3-content-xsd-failed-to-open-stream/60061) reports the same symptom.
- **Impact:** Log noise during bulk DOI deposit (hundreds of warnings). No functional impact.
- **Fix:** Bundle the Crossref XSD (and its MathML3 dependency) locally, or use an XML Catalog to redirect remote schema URLs to local copies. Affects `pkp/pkp-lib/classes/xslt/XMLTypeDescription.php` and the Crossref plugin's `filterConfig.xml`.

### 20. Crossref deposit errors: OJS doesn't persist failure details [confirmed]

Two separate bugs:

1. **`$msgSave` not set on success-with-failures path:** When Crossref returns HTTP 200 but with `failure_count > 0` in the response XML, OJS marks DOIs as ERROR but `$msgSave` is null (only populated in the HTTP exception handler). The error detail from Crossref's response is discarded.

2. **Schema sanitization drops plugin settings:** Even when `$msgSave` IS populated (e.g. on a 401 exception), `updateDepositStatus()` passes it to `Repo::doi()->edit()` but it never appears in `doi_settings`. The OJS 3.5 `PKPSchemaService::sanitize()` (line 323-326) strips any property not defined in the entity schema (`schemas/doi.json`), and `crossrefplugin_failedMsg`, `_batchId`, `_successMsg` are not in that schema. The `getObjectAdditionalSettings()` method exists but is never consulted by `EntityDAO::_update()`.

**Location:** `plugins/generic/crossref/CrossrefExportPlugin.php`, `depositXML()` (~line 367) and `updateDepositStatus()` (~line 403).

**Impact:** DOI management UI shows "Error" status but never shows error details. Debugging deposit failures requires checking container/CLI logs directly.

**Fix applied (permanent):** Core patch in `docker/ojs/patches/crossref-error-details.php`, applied at image build time via Dockerfile. Two changes:
1. Sets `$msgSave = (string)$response->getBody()` in the `failureCount > 0` path so error details are captured.
2. Writes `crossrefplugin_failedMsg`, `_batchId`, and `_successMsg` directly to `doi_settings` via `DB::table()` after `Repo::doi()->edit()`, bypassing the broken entity schema.

Patch is idempotent (safe to re-run). Verified on live — error details now visible in DOI management UI.

- **Not reported upstream** — the schema sanitization issue may affect other plugins beyond Crossref (Datacite, etc.).

## Scheduler / Jobs

### 21. `jobs.php work --stop-when-empty` doesn't exit [pr-candidate]

Laravel queue workers started with `jobs.php work --stop-when-empty` don't actually exit when the queue is empty. Root cause is a flag-parsing bug in `gatherWorkerOptions()`:

```php
'stopWhenEmpty' => $this->getParameterValue('stop-when-empty',
    in_array('stop-when-empty', $parameters) ? true : $workerConfig->getStopWhenEmpty()),
```

`HasParameterList::setParameterList()` stores bare flags as numeric-indexed values with the `--` prefix intact (e.g. `$parameters[2] = '--stop-when-empty'`). Both `getParameterValue('stop-when-empty')` (looks for a named key) and `in_array('stop-when-empty', $parameters)` (looks for value without `--`) fail to match. The flag is silently ignored. The same bug affects `--force`. The default `$stopWhenEmpty` in `WorkerConfiguration` is `false`, so the worker runs as a daemon indefinitely.

The fix is a one-line change in `pkp/pkp-lib/tools/jobs.php`: match `'--stop-when-empty'` (with dashes) in the `in_array` check, or use a proper `hasFlagSet()` method.

- **Not reported upstream** — related issues exist about worker behaviour (#9742, #9682, #9823) but none identify this specific parsing bug.
- **Impact:** Stale workers process jobs with old PHP code (opcache doesn't help — they loaded files at startup). Any code patches applied after workers start have no effect until workers are killed.
- **Fix applied:** Updated `blast-queue.sh` with three safeguards:
  1. Auto-kills stale `jobs.php work` processes before starting new ones
  2. Wraps workers in `timeout` (default 30 min) so they can't live forever
  3. Added `--kill` flag for manual cleanup (`blast-queue.sh --host=<your-server> --kill`)

### 22. `runScheduledTasks.php` throws PHP Fatal on every invocation (OJS 3.5) [needs-repro]

`runScheduledTasks.php` (the CLI cron entry point) triggers a `NotFoundHttpException` in `PKPRouter::getContext()` on every run. The call chain: `PKPScheduler::registerPluginSchedules()` → `PluginRegistry::loadAllPlugins()` → `PKPApplication::getEnabledProducts()` → `PKPRouter::getContext()`. `getContext()` expects an HTTP request to resolve the journal context, but there is no request in CLI mode.

```
PHP Fatal error: Uncaught Symfony\Component\HttpKernel\Exception\NotFoundHttpException
  in /var/www/html/lib/pkp/classes/core/PKPRouter.php:205
```

The error fires hourly (matching the OJS cron schedule). Despite the "Fatal", the scheduled tasks appear to complete — the heartbeat ping after `pkp-run-scheduled` succeeds. This suggests the exception may be caught by an error handler rather than being a true Fatal that halts execution. Needs reproduction on current `main` branch to confirm.

An earlier variant ([pkp/pkp-lib#6671](https://github.com/pkp/pkp-lib/issues/6671), "no router object when executing scheduled tasks") was fixed in January 2021 for OJS 3.3. The current issue may be a regression from the Slim→Laravel router migration in 3.5.

- **Not reported upstream** — likely introduced by the Slim→Laravel router migration.
- **Impact:** Log noise. One PHP Fatal per hour in the OJS container. No functional impact on scheduled tasks.
- **Workaround:** Excluded from the hourly monitoring check (`monitor-safe.sh`) — the grep now filters out `NotFoundHttpException.*PKPRouter` to avoid false alerts.

### 24. Scheduler `flock()` crash on cache lock file [ojs-bug]

OJS's web-based scheduler (`PKPScheduler::runWebBasedScheduleTaskRunner()`) crashes with a PHP Fatal when the file-based cache lock can't be acquired:

```
PHP Fatal error: Uncaught TypeError: flock(): Argument #1 ($stream) must be of type resource, false given
  in /var/www/html/lib/pkp/lib/vendor/laravel/framework/src/Illuminate/Filesystem/LockableFile.php:153
```

Call chain: `ScheduleServiceProvider` → `PKPScheduler::runWebBasedScheduleTaskRunner()` → `ScheduleTaskRunner::run()` → `CacheEventMutex::exists()` → `FileLock::acquire()` → `flock(false, ...)`. The underlying `fopen()` for the lock file returns `false` (likely a race condition or `/tmp` permissions issue), and `flock()` throws a TypeError on the non-resource.

Transient — fires occasionally (observed once per ~12 hours), self-resolves on next scheduler run. Same scheduler subsystem as issue #22 (both are web-based scheduler bugs from the Slim→Laravel migration).

- **Not reported upstream** — related to the same scheduler architecture as #22.
- **Impact:** Log noise. One PHP Fatal per occurrence. No functional impact on scheduled tasks.
- **Workaround:** Excluded from the hourly monitoring check (`monitor-safe.sh`) — the grep now filters out `flock().*LockableFile` to avoid false alerts.

### 25. `rebuildSearchIndex.php` queues jobs only — never indexes inline [by-design]

OJS 3.5's `tools/rebuildSearchIndex.php` dispatches one `UpdateSubmissionSearchIndexJob` per submission and returns. The actual indexing happens only when a queue worker (`jobs.php run`) processes those jobs. The tool's output says "scheduled" — not "completed" — for exactly this reason.

Consequence: any workflow that runs `rebuildSearchIndex.php` and then wipes the `jobs` table (e.g. `DELETE FROM jobs`) leaves the search index empty. Articles already indexed via the normal publish path (each `Publication::publish` dispatches its own indexing job) may still be searchable if those jobs later get processed by the cron scheduler, but the bulk rebuild produces no indexing work.

- **Impact:** Silent failure. Search returns no results (or only recently-published articles, picked up by the hourly scheduler cron). `submission_search_objects` stays empty or sparse. No error log.
- **Correct pattern:** always drain the queue after scheduling a rebuild:
  ```
  php tools/rebuildSearchIndex.php
  scripts/ojs/blast-queue.sh            # or jobs.php run --once in a loop
  ```
- **Regression history:** `backfill/html_pipeline/pipe7_import.sh` was changed in commit `82ba72d` (2026-03-31) from a drain loop to `DELETE FROM jobs`, with a misleading comment claiming "rebuildSearchIndex.php processes the core indexing inline". It doesn't. The live site ran with only the 2 most recent issues searchable from the March backfill until the bug was caught 2026-04-16. Monitoring didn't catch it because the check was `COUNT(*) > 0` — passed with any non-zero index. Fix: compare `COUNT(DISTINCT submission_id)` against the published submission count (now in `monitor-deep.sh`, `smoke-test.sh`, and `e2e/tests/wpojs-sync/ojs-search.spec.ts`).
- **Related gotcha:** pipe7's *pre-import* `DELETE FROM jobs` at line 266 is also destructive if legitimate pending jobs (DOI deposits, WPOJS sync, notifications) are queued. Out of scope for the #25 fix but worth auditing.

### 26. `recommendBySimilarity` query scales O(corpus × keyword-frequency) per article view [plugin-design]

The "Similar Articles" plugin (`plugins/generic/recommendBySimilarity`) runs a query on every article view that searches for other submissions matching any of up to 20 keywords extracted from the current article. For a thematically narrow journal whose corpus-wide keywords all match ≥50% of submissions, this query becomes catastrophically slow.

**Query shape** (from `APP\submission\Collector::searchPhrase()`):

```sql
SELECT s.* FROM submissions s WHERE s.submission_id IN (
  -- branch per keyword: keyword-index match OR title LIKE '%kw%' OR author LIKE '%kw%'
  SELECT ... FROM submission_search_objects ...       -- keyword arm
  UNION SELECT ... FROM publication_settings WHERE setting_value LIKE CONCAT('%', ?, '%')  -- title arm (leading wildcard = full scan)
  UNION SELECT ... FROM author_settings WHERE setting_value LIKE CONCAT('%', ?, '%')       -- author arm
) AND s.submission_id NOT IN (?)  -- self-exclude
ORDER BY match-count DESC LIMIT 6
```

Plus two correlated subqueries in the `ORDER BY` that each repeat the keyword-index join for ranking.

**Why it silently works for most journals:** keyword frequency is roughly Zipfian across a broad corpus — no single keyword matches more than a few percent of articles. The OR-branches stay small. Index lookups are quick.

**Why it failed here:** a journal-for-one-topic has its topic word in every article. For this journal's post-backfill state:

| keyword      | matching submissions | corpus share |
|--------------|---------------------:|-------------:|
| existential  | 1400                 | 100%         |
| analysis     | 1400                 | 100%         |
| world        | 1167                 |  83%         |
| experience   | 1143                 |  82%         |

Once the plugin's 20-keyword set includes "existential" or "analysis" (inevitable here), the query scans ~100% of the corpus three times over (three OR arms × keyword-index join × ranking subqueries). Measured: 60-2000 seconds per call. With 8 Apache workers, a dozen concurrent article views saturates the pool — site hangs.

**Why this was latent until 2026-04-16:** issue #25 left the search index near-empty (30 of 1400 submissions indexed). The `EXISTS (submission_search_objects ...)` subqueries returned empty fast regardless of keyword frequency. Fixing #25 populated the index, which unveiled this. Load went from ~0.5 to 14.8 within minutes of the index rebuild.

- **Not reported upstream** — the plugin behaviour is correct by design; it only pathologises on thematically-narrow corpora.
- **Impact:** catastrophic on journals like ours. Whole-site hang while apache workers wait on DB.
- **Mitigation (active):** stock plugin disabled via `UPDATE plugin_settings SET setting_value = 0 WHERE plugin_name = 'recommendbysimilarityplugin'`. Site responsive again.
- **Detection:** `monitor-deep.sh` now runs a slow-query probe (any `information_schema.processlist` entry >10s fails). `content-check.sh` now sweeps 10 random article pages with a 5s timeout. The slow-query probe would have caught this outage in under a minute. (An initial keyword-skew warning check was added and removed — the query itself took ~2:46 because of the same `GROUP BY k.keyword_text` over 4.2M rows that made the stock plugin slow; once `smarterSimilarArticles` took over, it was redundant with the slow-query probe and no longer worth its cost.)
- **Replacement plugin:** `plugins/smarter-similar-articles/` — OJS slug `smarterSimilarArticles`, admin label "Smarter Similar Articles". Renders the same "Related articles" sidebar from a pre-computed cache table (`smarter_similar_articles`). Similarity is computed offline by `scripts/ojs/build_smarter_similar_articles.py` — hybrid `0.4 × TF-IDF + 0.6 × embedding` scoring (TF-IDF via sklearn with `max_df=0.5` auto-filtering corpus-wide tokens; embeddings via sentence-transformers `BAAI/bge-base-en-v1.5`). Top 5 per article, section-isolation for Book Reviews, duplicate-import filter. Render path is a primary-key cache lookup — sub-millisecond, no corpus-skew exposure regardless of the stock-plugin pathology. Monitor-deep.sh has cache coverage (fail <85%, warn <93%) and staleness (fail >48h, warn >28h) checks. Full plugin docs: [`docs/smarter-similar-articles-plugin.md`](smarter-similar-articles-plugin.md).

### 27. `Core::cleanFileVar()` TypeError on non-UTF-8 request paths [ojs-bug]

`PKP\core\Core::cleanFileVar()` is declared with a `: string` return type but returns `null` when given input that fails UTF-8 sanitization (e.g. a bare `\xC0` byte). Any HTTP request whose path contains invalid UTF-8 therefore crashes with:

```
PHP Fatal error: Uncaught TypeError: PKP\core\Core::cleanFileVar(): Return value must be of type string, null returned
  in /var/www/html/lib/pkp/classes/core/Core.php:51
```

Call chain: `PKPApplication::execute()` → `Dispatcher::dispatch()` → `PluginRegistry::loadCategory('generic')` → `PKPApplication::getEnabledProducts()` → `PKPRouter::getContext()` → `PKPRouter::getRequestedContextPath()` → `Core::getContextPath()` → `Core::cleanFileVar('\xC0')` (returns null) → TypeError.

Easy to provoke from the outside — internet scanners routinely probe random byte sequences as URL paths. Each probe yields one PHP Fatal. The request would have returned a 404 either way; the fatal is just the PKP framework failing to handle it cleanly.

- **Not reported upstream** — should be either `: ?string` or coerce `null → ''`.
- **Impact:** Log noise. One PHP Fatal per malformed URL. No functional impact (the request fails anyway).
- **Workaround:** Excluded from the hourly monitoring check (`monitor-safe.sh`) — the grep now filters out `Core::cleanFileVar` to avoid false alerts. Same approach as #22 and #24.

### 28. `IssueHandler::initialize()` PHP Fatal on malformed issue/galley URLs [ojs-bug]

`APP\pages\issue\IssueHandler::initialize()` reads a galley id from `$args[1]` and, when present, calls `$issue->getId()` on the issue fetched via `getAuthorizedContextObject(ASSOC_TYPE_ISSUE)`. When the issue context fails to resolve, that object is `null` and the unguarded `$issue->getId()` crashes:

```
PHP Fatal error: Uncaught Error: Call to a member function getId() on null
  in /var/www/html/pages/issue/IssueHandler.php:79
```

Easy to provoke from the outside: a bot mangles an absolute URL into the issue path, e.g. `GET /<journal>/issue/archive/https:/<absolute-url>`. The router parses the stray `https:` segment as `$args[1]` (a truthy "galley id"), so the galley branch runs, but no valid issue is in context → `null->getId()` → Fatal. The authorization stack should have rejected the request with a 404 before `initialize()` dereferences a null issue. Observed as 3 hits in ~7 seconds from one scraper rotating spoofed User-Agents.

- **Not reported upstream** — `initialize()` should guard `$issue` (or the issue authorization policy should reject the request), returning 404 rather than a Fatal.
- **Impact:** Log noise. One PHP Fatal (HTTP 500) per malformed request. No functional impact — the request would 404 anyway, and no real content is affected.
- **Workaround:** Excluded from the hourly monitoring check (`monitor-safe.sh`) — the grep now filters out `getId() on null in …IssueHandler`. Same approach as #22, #24, and #27.

## Payments

### 17. Manual Payment plugin has no admin approval UI [known-gap]

The Manual Payment plugin (`plugins/paymethod/manual`) lets non-subscribers request article purchases: the buyer sees a "Send notification of payment" button, which emails the journal manager. But there is no admin UI to approve/fulfil the payment. The payment appears in Payments > Payments as a log entry, but with no action button. The only way to complete a manual payment is direct DB insertion into `completed_payments` or calling `OJSPaymentManager::fulfillQueuedPayment()` programmatically.

Additionally, a related bug ([pkp/pkp-lib#11121](https://github.com/pkp/pkp-lib/issues/11121), open) shows that in OJS 3.4 and 3.5, the "Send notification of payment" button itself throws an HTTP 500 due to a missing "From" header in the email. This makes the Manual Payment plugin essentially non-functional in current versions.

- **Confirmed upstream:** [pkp/pkp-lib#6136](https://github.com/pkp/pkp-lib/issues/6136) — open since 2020, unresolved. The issue confirms the plugin has no completion/approval mechanism. Six years without a fix.
- **Impact:** Cannot use Manual Payment as a fallback when PayPal is unavailable.
- **Workaround:** Use PayPal plugin (which auto-completes payments on callback).

### 18. PayPal sandbox rejects all payments for non-US developer accounts [third-party]

Two separate issues confirmed:

**a) Expired sandbox credentials (fixed 2026-03-21).** Original sandbox app credentials returned 401 "Authentication failed". Fixed by creating a fresh sandbox app at developer.paypal.com.

**b) Sandbox rejects buyer approval (confirmed 2026-03-21).** With valid credentials, the PayPal REST API successfully creates the payment order and redirects to `sandbox.paypal.com`. The buyer logs in, the "Pay" button appears briefly, then rejects with "This transaction has been declined in order to comply with international regulations." Tested and fails with:

- UK and US sandbox buyer accounts
- GBP and USD currencies
- UK IP and US VPN
- Via OJS and via standalone script (`scripts/dev/test-paypal.js`) — confirms the issue is 100% PayPal sandbox, not the integration

Upstream reports confirm the problem affects non-US accounts generally (Japan, Germany also confirmed), not just UK.

- **Reported upstream:** [paypal/paypal-js#511](https://github.com/paypal/paypal-js/issues/511) — closed for inactivity (2025-03-26). PayPal's Checkout team could not reproduce. Related: [woocommerce/woocommerce-paypal-payments#3608](https://github.com/woocommerce/woocommerce-paypal-payments/issues/3608) (same error message).
- **Standalone reproduction:** `node scripts/dev/test-paypal.js` — creates a PayPal order via REST API, opens sandbox checkout in Playwright, logs in as buyer, captures the rejection. No OJS involved. Screenshot saved to `scripts/paypal-sandbox-result.png`.
- **Impact:** Cannot complete the PayPal purchase flow from a developer environment. The OJS integration is correct (creates order, redirects to PayPal, return URL wired up), but the sandbox buyer approval step is blocked.
- **Resolution:** PayPal abandoned in favour of Stripe (2026-03-22). See `private/stripe-live-checklist.md`.

## Administration

### 29. Plugin admin grid 500s when `versions` table holds two `current=1` rows for the same plugin [self-inflicted]

Opening Administration > Settings > Website > Plugins (or any page that fetches `grid/settings/plugins/settings-plugin-grid/fetch-grid`) returns HTTP 500. Log:

```
PHP Fatal error: Uncaught PDOException: SQLSTATE[23000]: Integrity constraint violation:
  1062 Duplicate entry 'plugins.generic-staticPages-1-2-0-0' for key 'versions_unique'
  … INSERT INTO versions … VALUES (1, 2, 0, 0, …, 1, 'plugins.generic', 'staticPages', …)
```

**Root cause:** The `versions` table had two rows for `staticPages` (`1.0.0.0` and `1.2.0.0`), both with `current=1`. OJS's bundled-plugins install registers `staticPages 1.2.0.0` (the version that actually ships with OJS 3.5); our `scripts/ojs/setup-ojs.sh` then fired a hardcoded `INSERT IGNORE ... VALUES (1, 0, 0, 0, ...)`, adding a second row. `VersionDAO::getCurrentVersion` returned `1.0.0.0` (the later-installed row). Next plugin-grid render: `PluginGridHandler::loadCategoryData` compared disk (`1.2.0.0` from `version.xml`) against DB (`1.0.0.0`) and called `insertVersion`, which:

1. `UPDATE versions SET current=0 WHERE product='staticPages'` — flips both rows to `current=0`.
2. `INSERT INTO versions ... VALUES (1, 2, 0, 0, ...)` — fails on `versions_unique` because `1.2.0.0` already exists.

The UPDATE commits, the INSERT rolls back, and the table is now stuck at *no* `current=1` row for `staticPages`, so every subsequent grid load retries the same failing flow.

**Why only `staticPages`:** of the four plugins `setup-ojs.sh` explicitly registered (`staticPages`, `inlineHtmlGalley`, `archiveChecker`, `stripe`), only `staticPages` is bundled with OJS. The other three are custom plugins in this repo, so the OJS image doesn't pre-register them — the hardcoded `INSERT` creates the only row and there's no collision.

- **Impact:** Plugin admin page unusable until fixed. No other pages affected.
- **Recovery SQL** (run once per affected DB):
  ```sql
  UPDATE versions SET current=1
    WHERE product='staticPages' AND major=1 AND minor=2 AND revision=0 AND build=0;
  DELETE FROM versions
    WHERE product='staticPages' AND major=1 AND minor=0 AND revision=0 AND build=0;
  ```
- **Prevention:** removed the `staticPages` `INSERT` from `scripts/ojs/setup-ojs.sh` — the plugin is bundled with OJS and registers itself. Only the `plugin_settings` enable row is still written. For the three custom plugins we still `INSERT IGNORE` a version row: harmless today (versions match disk), but latent drift risk if anyone bumps `<release>` in a plugin's `version.xml` without updating the script.

### 30. No OJS email ever delivered — 3.3-style SMTP config ignored by 3.5, From address unverified [config]

Password-reset (and all other) emails silently failed since go-live. Two stacked causes:

1. **Wrong transport key.** `config.inc.php.tmpl` set `default = sendmail` plus the OJS 3.3-style `smtp = On` toggle. OJS 3.4+ picks the transport solely from `[email] default` (see `PKPContainer::getDefaultMailer()`), so the Resend SMTP settings were never read and mail was piped to the container's unconfigured exim4, failing with `421 Unexpected failure` (visible as a `php:notice` in the Apache log on `POST /ea/login/requestResetPassword`).
2. **Placeholder From address.** After switching to `default = smtp`, Resend rejected sends with `550 The example.com domain is not verified` — the **site-level** contact (`site_settings.contactEmail`) was still the installer default `admin@example.com`. The reset mailable sends from the site contact, not the journal contact.

- **Fix:** `default = smtp` in the template (deployed 2026-07-11, live config patched in place — takes effect without restart since config is read per request); `site_settings.contactEmail` → `journal@existentialanalysis.org.uk`, `contactName` → `Existential Analysis`. Verified end-to-end: reset email delivered to inbox.
- **Gotcha:** the dead `smtp = On` key survived two OJS upgrades in the template and looked perfectly healthy. When mail misbehaves, check what `Config::getVar('email', 'default')` resolves to before touching SMTP settings.

### 31. 237 synced members locked out — WpCompatibleHasher couldn't verify legacy WP phpass hashes [bug]

Members who hadn't logged into WP since its 6.8 bcrypt migration (April 2025) still have `$P$B…` phpass hashes in `wp_users`. The sync copies hashes verbatim into OJS, and `WpCompatibleHasher::check()` only handled `$wp$…` and `$2y$…` — a `$P$` hash fell through to `password_verify()`, which always returns false. Those members (including a Journal editor) could not log into OJS with **any** password, and couldn't recover via reset email because of issue 30.

- **Fix:** ported phpass 0.3 `crypt_private` (as bundled in WP <6.8) into the hasher with `hash_equals` comparison; verified hashes lazy-rehash to native bcrypt on first login, same as the `$wp$` path. Unit-tested against the canonical phpass suite vector plus an independently generated WP-cost vector.
- **Hash census on live at time of fix:** 788 `$2y$` (native), 396 `$wp$` (WP 6.8+), 237 `$P$` (legacy phpass), 1 corrupt (see 32).

### 32. Editorial accounts inaccessible — assign-roles.sh emails didn't match WP member emails; shared admin retired [config]

`scripts/ojs/assign-roles.sh` matches `private/editorial-roles.json` entries to OJS users **by email**. Four entries used aliases/secondary addresses that didn't match the person's WP membership email, so instead of adding roles to their synced member accounts, the script created brand-new accounts with cryptographically random passwords and `must_change_password=1`. With reset email broken (issue 30), those accounts were unusable by anyone, ever. The random-suffix usernames (`ondinesmulders964`, `martinadams947`, `richardswann589`) come from the script's collision handler (`shuf -i 100-999`) colliding with the synced accounts.

- **Fix (live, 2026-07-11):** editor roles + masthead flags moved to the synced member accounts (Ondine 731, Martin 753, Simon 1083, Richard 892); the four orphan accounts (1376, 1377, 2063, 2064) deleted after confirming zero activity; `editorial-roles.json` updated to the real WP member emails. Michal Jablonski has no WP account, so his script-created account (1378) stays.
- **Gotcha:** the Editorial Masthead page 500'd (`getId() on null` in `AboutContextHandler`) after the users were deleted — `Repo::userGroup()->getMastheadUserIdsByRoleIds()` caches masthead user IDs in the Laravel file cache (`cache/opcache`). Clear it after any direct-SQL masthead/user surgery.
- **Also:** the shared `admin` account (user 1) was disabled — its bcrypt hash was corrupt anyway (54 chars: a hand-run SQL `UPDATE` had let the shell eat `$…` tokens from the hash). Kept, not deleted: ~96k `event_log` rows and 4,200 `submission_files.uploader_user_id` reference it from backfill imports. Its API key is only used by `setup-ojs.sh` at environment-build time. Site admin lives on the named `adamknowles` account. When hand-writing bcrypt hashes in SQL, single-quote the shell string or pipe via stdin.

### 33. Unpublishing an issue reverts every article to "scheduled" and silently de-indexes them [by-design]

To remove one book review from a published back issue's TOC (33.2), an editor unpublished the whole issue — the UI offers no per-article "remove from TOC" on a published issue, so "Unpublish Issue" looks like the way in. Unpublishing an issue:

- sets `issues.published = 0` — the issue vanishes from the archive and every article page in it 404s for readers;
- flips every publication in the issue from published (3) to scheduled (5) — logged as `publication.event.unpublished` + `publication.event.scheduled` per article in `event_log`;
- dispatches per-article jobs that delete the articles' rows from `submission_search_objects` — they silently disappear from site search.

Separately unpublishing a single publication knocks it to queued (1); it stays assigned to the issue (`publications.issue_id` and `date_published` are kept).

Nothing is deleted — galleys, files, metadata, DOIs, and citations all survive. But there is no clean undo: republishing the issue via the UI restores the *scheduled* articles yet not an individually-unscheduled one, and nothing reinstates the search index rows short of a full `rebuildSearchIndex.php` + queue drain (#25). OJS has no per-issue or per-submission reindex CLI.

- **Impact (2026-07-13):** entire 21-article issue publicly invisible for ~2¼ hours; all its articles missing from search until reindexed.
- **Restore procedure used:** SQL flips (`issues.published=1`; `publications.status=3` and `submissions.status=3` for the issue's articles) — deliberately bypasses publish hooks so nothing re-fires (DOI deposit was off anyway, `automaticDoiDeposit=0`) — then `rebuildSearchIndex.php` + drain per #25. Verified: pages 200, archive listing back, search hits restored, index coverage = published count.
- **Detection gap:** no monitor noticed. URL monitors probe fixed article IDs outside the affected issue, and the content-check random sweep samples only *published* articles — a whole unpublished issue is invisible to it. A published-issue-count check (analogous to the index-coverage check added for #25) would catch this class.
- **Editor guidance:** metadata of a published article can be edited directly (Publication tab → edit → Save); unpublishing the issue is never required for that and takes the whole issue offline. Added to `docs/support-runbook.md`.

### 34. `jobs.php total` counts every queue but `run` drains only the default queue [cli-quirk]

The CLI pairing invites a broken pattern: "loop `run` while `total` > 0". `total` is `Repo::job()->total()` — all queues, no queue filter (only `--failed`). `run` processes only `--queue=` or the configured default (`queues.default_queue`, fallback `queue`). Jobs in any other queue — e.g. `jobs.php test` dispatches into `queuedTestJob` — keep `total` nonzero forever while `run` reports "No jobs available", so a drain loop keyed on `total` spins until its deadline.

- **Impact:** `scripts/ojs/blast-queue.sh` workers idle-looped to their 30-minute deadline whenever jobs sat in a non-default queue. Harmless for real workloads (search indexing, DOI deposits, and notifications all use the default queue) but slow and confusing.
- **Fix (2026-07-13):** workers now also exit when `run --once` prints its empty-queue message, reporting how many jobs remain in out-of-scope queues. Worst case if PKP rewords the message is the old idle-to-deadline behaviour, never a wrong drain.
- **Related tooling bug found the same day:** blast-queue.sh's count parsing used `grep -oP` with an `|| echo 0` fallback. BSD grep (macOS) has no `-P`, so run from a Mac the script misread any queue as empty and exited without doing anything — the same failure mode as #25 (a drain that silently doesn't drain), and the same pattern silently disabled the server-load guard. Parsing is now portable (`grep -oE`), the queue-size check errors out rather than guessing zero, and `--env=` was added so local mode works outside the devcontainer. See `docs/blast-queue.md`.

### 35. Root-owned article files break editorial uploads ("HTTP Error.") and galley deletes [self-inflicted]

Every backfill import runs `php tools/importExport.php` via `docker exec` as root, so the article directories and files it creates under `/var/www/files/journals/` are `root:root`. Apache runs as `www-data`. Consequences, all silent until an editor touches an imported article:

- **Galley upload** fails with plupload's bare "HTTP Error." — server side it's a PHP Fatal `UnableToWriteFile … Permission denied` writing into the root-owned article directory.
- **Galley delete** 500s (`Unable to delete file …`) — worse, OJS deletes the DB rows *before* the file deletion throws, leaving the publication with a galley half-removed (we lost a PDF galley's DB rows this way; the file stayed on disk).
- **Root-run CLI jobs** (`jobs.php run` via docker exec) leave root-owned Laravel cache entries the same way — the likely mechanism behind the scheduler `flock(): argument must be resource, false given` fatals logged as #24 (`fopen` on a root-owned cache file returns false for www-data first).

- **Fix (2026-07-13):** `pipe7_import.sh` now chowns `/var/www/files/journals` and `/var/www/html/cache` to `www-data:www-data` after every import run, so imports self-heal on both dev and live.
- **Gotcha:** a failed galley delete is not transactional. If an editor reports "HTTP Error." on upload, check for half-deleted galleys (`publication_galleys` rows with dangling or NULL `submission_file_id`) from any delete attempts that preceded it.

### 36. Galley "Upload File" wizard replaces the live file immediately — Continue/Cancel don't gate it [ojs-design]

The production-stage upload wizard (Production → Galleys → edit galley → Upload a File Ready for Publication) presents three steps — "1. Upload File", "2. Review Details", "3. Confirm" — with Continue and Cancel buttons. The step labels and buttons imply the replacement happens at "Confirm". It doesn't: the moment the file lands in step 1's drop zone, OJS uploads it and swaps the galley's current file (`submission_files.file_id`) to the new upload. Steps 2–3 only edit metadata, and **Cancel does not revert the replacement**. Uploading the wrong file — any file, even a PNG onto a PDF galley — immediately changes what readers download, with no confirmation and no undo in the UI.

Verified on 3.5: an accidental screenshot upload as a "revision" of the PDF galley instantly served `image/png` to readers on a published article.

- **Recovery:** the previous file survives as a prior revision in `submission_file_revisions`. Point `submission_files.file_id` back to the old `file_id`, delete the bad revision row, delete the bad `files` row and its file on disk, and restore the `submission_file_settings` `name` value (the display name is overwritten by the upload and is not revision-tracked).
- **Recovery caveat:** this only works when the new file was uploaded *as a revision of* the existing file. Deleting a galley and creating a new one leaves no revision trail — the old file's DB rows are gone (and per #35, possibly half-gone). For pipeline-imported articles the true source of record is the backfill output, so a reimport of the issue is always a fallback.
- **Editor guidance:** treat the upload drop zone as the commit action. Don't "try" a file to see what happens — see `docs/support-runbook.md`.

### 37. Whole-issue PDF galleys duplicate every article — content corrections must be applied there too [gotcha]

Each back issue carries a whole-issue PDF galley alongside the per-article galleys. It contains a copy of every article's content, and nothing in the article pipeline touches it: an article correction applied via pipe2→pipe7 (or via the editorial UI) leaves the uncorrected text sitting in the issue PDF, still served to readers and still on disk.

Two extra wrinkles found while applying an article redaction to 33.2:

- **Stale import IDs (fixed 2026-07-13):** pipe8's issue remap covered `issues`/`issue_settings`/`issue_galleys` but not `issue_files.issue_id`, and never moved the on-disk `issues/<id>/` directory — so every reimport left the galley's file row pointing at the import-time issue ID and accumulated another stale directory. Found at scale: all 68 galleys crossed on both dev and live; 2,897 orphan `issue_files` rows and 3.1GB of stale copies on dev (861 files), 340 rows / 509MB on live. Cleaned up (galley row = source of truth: file moved to the galley's issue dir, row re-pointed, orphans and unreferenced files deleted; tables dumped first). pipe8 now remaps `issue_files` and moves the directory, so this class is closed. If it ever recurs, sweep with: `find /var/www/files/journals/1/issues -name "vol-X-iss-Y.pdf"`.
- **Pipeline inputs stay unredacted:** the archival source (`backfill/input/`) is deliberately left untouched, so a re-run of the split pipeline would regenerate unredacted split PDFs for corrected articles. Check `_manual_html`/redaction notes in the volume's toc.json before re-splitting. For the *issue* PDF, a corrected version placed at `backfill/private/output/<vol.iss>/issue-galley.pdf` takes precedence in `pipe9_issue_galleys.sh`, so future galley uploads use it automatically (33.2's re-typeset PDF lives there).

### 38. pipe4b cache hits reused the cached row's stale ref_id — DOI hangs on the wrong reference after refs shift [tooling-bug]

`doi_matches.json` lookups are keyed on reference *text* (by design, resilient to reordering), but each cached row also stores the `ref_id` it had when first matched — and on a cache hit `process_article` appended the cached row **verbatim**. `write_dois_to_jats` keys on `ref_id`, so after a reference was deleted (renumbering everything after it), the cached row's stale id pointed at whichever reference now occupied that position. Concretely: removing an orphaned reference from a 33.2 book review shifted Upton (ref5→ref4), and Upton's own-journal DOI got written onto the reference now sitting at ref5 (Van der Kolk). The verbose log looked correct throughout — it prints the *current* ref_id while appending the stale one — and the misplaced pub-id then self-validates on later runs (the ref "already has a DOI").

- **Impact:** wrong DOI served in the JATS galley and written to `citation_settings` by pipe9b for ~3 hours until caught. Only bites when a reference is added/removed between cache creation and a pipeline rerun — the first time that had ever happened.
- **Fix:** cache hits are re-stamped with the current `ref_id`/text before appending (`dict(cached, ref_id=ref_id, text=text)`). Caches self-heal on the next cache-mode run (the run rewrites `doi_matches.json` from results).
- **Caught by:** the successor-system import validating its hand-checked JATS against the regenerated bytes. Worth remembering that the OJS-side symptom (a `10.65828/…` own-prefix DOI on a reference to an external book) is cheap to grep for after any rerun that changes a ref list.

### 39. Two heavy jobs at once took the whole box down [ops]

Running `pipe7_import.sh --force` on a 35MB issue XML at the same time as a
CI-triggered Harbour deploy (Docker + Astro build) exhausted the box. Every
vhost went down — OJS, the new site, Harbour, Outline, Umami — and Better Stack
alerted on all of them. CPU sat pinned at 200% (both vCPUs) with near-zero disk
I/O, which is why `ssh` failed *during banner exchange*: no process could get a
slice, sshd included.

The box is **2 vCPUs / 3.8 GB** running thirteen containers (OJS + MariaDB, WP +
MariaDB, Harbour + Postgres, Outline + Postgres + Redis, Umami + Postgres,
Caddy, Adminer). It has no headroom for two builds' worth of work.

*(Since this incident, a 3 GB swapfile was added — 2026-08-04, fstab-persisted,
swappiness 10 — and it ended the hard freezes. It does not change the conclusion
above: what pinned the box here was CPU, both vCPUs at 200% with near-zero disk
I/O, and swap does not buy CPU.)*

- **Recovery:** confirmed via `hcloud server metrics` that CPU was flat and disk
  I/O ~0, so nothing was mid-write, then `hcloud server reboot` (graceful ACPI,
  *not* `reset` — a hard power cycle with MariaDB and Postgres running is how a
  10-minute outage becomes a data-loss incident). Back in ~90 seconds, all
  containers healthy, no data lost.
- **Diagnosis without SSH:** `hcloud server metrics sea-live --type cpu|disk`
  works when the box won't answer. Flat CPU + no disk I/O = spinning process,
  safe to reboot. Rising disk I/O = something is writing, wait it out.
- **Rule:** never start a pipeline import when CI might deploy. Check
  `gh run list --limit 1` first, and don't push to either repo while an import
  is running. Watch `free -m` during the import if in any doubt.
- **Also bitten:** an earlier CI deploy failed with `client_loop: send
  disconnect: Broken pipe`. That was not a deploy bug — it was the box already
  going under.

### 40. pipe4 run standalone silently moved citations between articles [tooling-bug]

`pipe4_extract_citations.py` moves references from the JATS *body* into back
matter. Run a second time, the body no longer holds them, so it re-derives the
back matter from whatever is left. On 37.2 that cost article 13 four of its ten
references (it has three reference lists — main plus two appendices — and only
the tail one is extracted).

What made it dangerous: the issue total stayed at **335**, because article 16
gained exactly the four that article 13 lost. Checking the total said "no
change" while two articles were wrong.

- **Rule:** `pipe4` follows `pipe3`, always. `pipe3` regenerates the JATS with
  references back in the body, which is the state `pipe4` expects. Never run
  `pipe4 --extract` on its own against already-extracted JATS. (CLAUDE.md already
  says run the full pipe2→pipe6 chain; this is what happens if you don't.)
- **Verify per article, not in total.** Compensating changes hide in a sum.
  Diff the per-article counts against the previous run before importing.

### 41. OJS database hit a 2GB size alert with ~300MB of real content — session and search-index bloat [ops]

The daily DB-size check tripped its 2GB threshold. The breakdown said the
threshold was right and the database was wrong: of 2070.9MB, only ~300MB was
journal content.

- **`sessions` (275MB, 339k rows):** OJS 3.5's Laravel session handler writes a
  DB row for every anonymous visitor — mostly crawlers, here ~12.5k/day. GC
  honours the ~30-day session lifetime, so steady state was 339k rows of which
  only **54** belonged to logged-in users.
- **`submission_search_object_keywords` (1470MB):** rebuilt to 507MB. Repeated
  reindexing (delete + reinsert) fragments InnoDB tablespaces, and freed pages
  still count toward `information_schema` sizes.

Fix, with the site up throughout (~1 min of DB work total):
`DELETE FROM sessions WHERE user_id IS NULL AND last_activity <` (now − 2 days)
— 285,694 rows — then `OPTIMIZE TABLE` on both tables (InnoDB does
recreate + analyze). Result: **2070.9MB → 845.1MB**. Search verified working
after the rebuild (query returns article summaries).

- **Rule:** deleting rows never shrinks a reported InnoDB size — only a table
  rebuild (`OPTIMIZE TABLE`) returns the space. When a DB "grows", check the
  anonymous share of `sessions` and the search tables' rebuilt-vs-actual size
  before treating it as content growth or raising the threshold.

**Design assessment.** Row-per-request DB sessions is stock Laravel plumbing;
the OJS problem is adopting it unmodified for a public journal frontend whose
traffic is mostly crawlers that never return a cookie. There is no separate
retention for guest vs authenticated sessions and no built-in pruning tool, so
the single knob (`session_lifetime`, here 30 days — really a "keep members
signed in" setting) also governs how long crawler junk is kept. Result: ~97%
of the sessions table is worthless rows retained for a month, inflating every
nightly dump, and trimming them requires hand-written SQL outside the
application. **Decision: leave as-is, no purge cron** — this deployment is
being replaced by the successor system, and upkeep of this kind is part of the
reason. The daily size check remains the backstop.

### 42. Author name change end-to-end — the copies nothing recomputes and the tools that had never run remotely [gotchas, fixed]

First full author-name change (33.1, 2026-08-06: contributor renamed, re-typeset
issue PDF supplied) exercised the §1c fast path against live for the first time
and surfaced five gaps. All are fixed in code or captured in the runbook; the
checklist in `new-issue-runbook.md` §1c is now the procedure.

- **`copyrightHolder` was left behind.** It's stamped at publish time as
  `<first author> (Author)` (all 1,422 archive rows follow that form, first
  author only even for multi-author articles) and nothing recomputes it — so
  the article page's DC.Rights meta kept the old name after pipe13 patched the
  author rows. pipe13 now compares it against the expected form and patches it,
  which also self-heals drift from before the fix.
- **Orphaned `authors` rows from pre-remap-era imports still carried the old
  name** — 13 of them, attached to publication ids that no longer exist (the
  same import-id churn class as #37; pipe8 cleans orphan *citations*, not
  authors). Invisible to readers but the name was still in the DB. Swept by
  hand; sweep query: `SELECT a.author_id FROM authors a LEFT JOIN publications
  p ON p.publication_id=a.publication_id WHERE p.publication_id IS NULL`.
- **pipe13 couldn't read the committed toc.json** — it joined relative
  `split_pdf` paths to the toc's own directory, but the post-#incident
  (2026-08-03) convention is repo-root-relative `./backfill/...` paths. It had
  only ever run against split2-written absolute paths. Fixed (root-relative
  first, toc-dir fallback) — and split2 itself now writes `./`-relative paths
  instead of reintroducing absolute ones on every re-split.
- **pipe9's remote mode had never actually worked as documented** — it scp'd
  as `root@` with a hardcoded key while every other remote op resolves the
  deploy user, then its `&& rm` of the root-owned `/tmp` file failed even when
  the upload succeeded, reporting "copy failed" after a *successful* container
  copy. Fixed to use resolve-ssh's SCP settings. If it ever reports copy failed
  again: the DB is untouched (copy runs first), safe to rerun.
- **Re-split churn is not signal.** PyMuPDF's save isn't byte-deterministic, so
  re-splitting from a re-typeset input rewrites all twenty split PDFs; text-diff
  against git (only the corrected article should differ) and `git checkout` the
  rest rather than committing noise. The md5 comparison that matters is
  local pipeline output ↔ OJS filesDir ↔ Harbour uploads, and those came out
  identical.

Also confirmed, not bugs: the scoped reindex leaves the old name's keywords in
`submission_search_keyword_list` as dead dictionary entries (nothing maps to
them — searching the old name finds nothing); Crossref's REST API shows the old
metadata for hours after a confirmed redeposit (`dois.status=3` is the truth,
not api.crossref.org); and the *member* records (OJS user, live WP account,
Harbour members row) still carry the old name — accounts are member data, not
article data, and renaming them is the member's and membership secretary's
call.

### 43. Every secret sits in a web-root file, guarded only by its first comment line [design]

OJS keeps the database password, `app_key`, `api_key_secret` and the SMTP
password in `config.inc.php`, inside the web root. The only thing stopping the
web server handing it out is the file's first line, `; <?php exit; // DO NOT
DELETE?>`: PHP runs the file and exits before printing anything. Any templated,
generated or hand-edited config that loses that line is served as text to
anyone who asks.

- **Verdict:** a fragile design, and the primary cause. It is one reason the
  Society is replacing OJS.
- **Here:** the template omitted the line until #48. The fix is the guard line,
  an entrypoint that refuses to start without it, and Caddy answering 404 for
  paths never meant to be served.
