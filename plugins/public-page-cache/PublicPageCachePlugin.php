<?php

/**
 * Public Page Cache plugin
 *
 * Lets Cloudflare keep a copy of the journal's public pages for signed-out
 * visitors, so a flood of them is answered there and not here. OJS gives every
 * visitor a session: a cookie, and a form token in every page's <head>. For a
 * visitor who arrives with no cookie, on one of the listed kinds of page, this
 * takes both out and marks the reply as shareable. Everybody else's replies
 * are untouched. Which, and why: PublicPageRules.php and
 * docs/public-page-cache.md. Cloudflare's half is cloudflare-rule.json.
 *
 * Deploy to: plugins/generic/publicPageCache/ in the OJS installation.
 * Requires OJS 3.5+.
 */

namespace APP\plugins\generic\publicPageCache;

use APP\core\Application;
use APP\issue\IssueAction;
use APP\submission\Submission;
use Illuminate\Support\Facades\DB;
use PKP\config\Config;
use PKP\plugins\GenericPlugin;
use PKP\plugins\Hook;

class PublicPageCachePlugin extends GenericPlugin
{
    private $request = null;
    private $templateMgr = null;
    private string $kind = '';
    private string $uri = '';

    public function register($category, $path, $mainContextId = null)
    {
        $success = parent::register($category, $path, $mainContextId);
        if ($success && $this->getEnabled()) {
            // After every other plugin has loaded, before the page is built.
            Hook::add('Dispatcher::dispatch', $this->begin(...));
        }
        return $success;
    }

    public function isSitePlugin()
    {
        return true;
    }

    public function getDisplayName()
    {
        return __('plugins.generic.publicPageCache.displayName');
    }

    public function getDescription()
    {
        return __('plugins.generic.publicPageCache.description');
    }

    public function begin(string $hookName, array $args): bool
    {
        $request = $args[0];
        $context = $request->getContext();
        if (!$context || !PublicPageRules::isAnonymous($_SERVER, $_COOKIE) || PublicPageRules::wantsPart($_SERVER)) {
            return Hook::CONTINUE;
        }
        $this->uri = (string) ($_SERVER['REQUEST_URI'] ?? '');
        $kind = PublicPageRules::kind((string) ($_SERVER['REQUEST_METHOD'] ?? ''), $this->uri, (string) $context->getPath());
        if ($kind === null
            || !$this->addressIsOurs($request)
            || count((array) $context->getSupportedLocales()) !== 1 // guard: one-language
            || $this->accessDependsOnAddress((int) $context->getId())
        ) {
            return Hook::CONTINUE;
        }

        $this->request = $request;
        $this->kind = $kind;
        if ($kind === PublicPageRules::GALLEY) {
            // Nothing is buffered until OJS redirects: the other outcome is
            // the file itself, which must stream, and is never shared.
            Hook::add('Request::redirect', $this->onRedirect(...), Hook::SEQUENCE_LAST);
        } else {
            Hook::add('TemplateManager::display', $this->onDisplay(...), Hook::SEQUENCE_LAST);
            ob_start($this->finish(...));
        }
        return Hook::CONTINUE;
    }

    /** OJS writes the address it was called by into its links; a forged one must not be kept. */
    private function addressIsOurs($request): bool
    {
        return rtrim((string) $request->getBaseUrl(), '/') === rtrim((string) Config::getVar('general', 'base_url'), '/'); // guard: base-url
    }

    /**
     * OJS can let a whole institution in by its network address, with no sign-in
     * and no cookie. Its readers would then see full text on the same address
     * where others see the notice to log in, so with any such subscription on
     * the books, current or not, nothing is shared.
     */
    private function accessDependsOnAddress(int $journalId): bool
    {
        return DB::table('institutional_subscriptions')
            ->join('subscriptions', 'institutional_subscriptions.subscription_id', '=', 'subscriptions.subscription_id')
            ->where('subscriptions.journal_id', $journalId)
            ->exists(); // guard: institutions
    }

    public function onDisplay(string $hookName, array $args): bool
    {
        $this->templateMgr = $args[0];
        return Hook::CONTINUE;
    }

    public function onRedirect(string $hookName, array $args): bool
    {
        $base = (string) Config::getVar('general', 'base_url');
        if (PublicPageRules::isSignInRedirect((string) $args[0], $this->uri, $base, (string) $this->request->getContext()->getPath())) {
            ob_start($this->finish(...));
        }
        return Hook::CONTINUE;
    }

    /** Output callback: the whole reply, before any header has gone. */
    public function finish(string $body, int $phase): string
    {
        try {
            $whole = ($phase & PHP_OUTPUT_HANDLER_START) && ($phase & PHP_OUTPUT_HANDLER_FINAL);
            if (!$whole || headers_sent() || $this->request->getUser() || !$this->isOpenToAll()) { // guard: signed-in-late
                return $body;
            }
            $session = $this->request->getSession();
            $shared = PublicPageRules::shareable(
                $this->kind,
                (int) http_response_code(),
                headers_list(),
                $body,
                (string) Config::getVar('general', 'session_cookie_name', 'OJSSID'),
                [(string) $session->getId(), (string) $session->token()]
            );
            if ($shared === null) {
                return $body;
            }
            header_remove('Set-Cookie'); // guard: drop-cookie
            header('Cache-Control: no-store');
            header(PublicPageRules::edgeHeader());
            return $shared;
        } catch (\Throwable $e) {
            header_remove('Cloudflare-CDN-Cache-Control');
            error_log('publicPageCache: reply not shared: ' . $e->getMessage());
            return $body;
        }
    }

    /**
     * Second opinion on the full text. Signed out and with no institutions, OJS
     * grants access only to what is open to everybody. If a page says "has
     * access" to something that isn't, some rule this plugin doesn't know let
     * this visitor in, and the page is not shared.
     */
    private function isOpenToAll(): bool
    {
        if ($this->kind !== PublicPageRules::PAGE) {
            return true;
        }
        if (!$this->templateMgr) {
            return false;
        }
        $issue = $this->templateMgr->getTemplateVars('issue');
        if (!$this->templateMgr->getTemplateVars('hasAccess') || !$issue) {
            return true;
        }
        if (!(new IssueAction())->subscriptionRequired($issue, $this->request->getContext())) {
            return true;
        }
        $publication = $this->templateMgr->getTemplateVars('publication');
        return str_contains($this->uri, '/article/') && $publication
            && (int) $publication->getData('accessStatus') === Submission::ARTICLE_ACCESS_OPEN; // guard: open-to-all
    }
}
