<?php

/**
 * Which of the journal's replies a shared cache may keep, and what is taken
 * out of them first. No OJS in here, so tests/ exercises all of it directly.
 *
 * Everything fails closed: a request or reply that is not positively
 * recognised is left exactly as OJS made it (`no-store`, with its cookie).
 *
 * Each "guard:" comment names a protection tests/mutation-test.php removes to
 * show the tests notice. Keep the comment on the guard's own line.
 */

namespace APP\plugins\generic\publicPageCache;

class PublicPageRules
{
    /** An HTML page: the journal's front page, an issue, the archive, an article. */
    public const PAGE = 'page';
    /** A citation file (RIS, BibTeX) or a formatted citation. */
    public const CITATION = 'citation';
    /** A full-text link. Only OJS's "sign in first" redirect may be kept, never the file. */
    public const GALLEY = 'galley';

    /** Seconds Cloudflare may serve a copy. Also the longest a correction can lag without a purge. */
    public const LIFETIME = 3600;

    /**
     * True only when nothing in the request can identify anyone. ANY cookie
     * counts, not just the session's: a "remember me" cookie signs a reader in
     * without one.
     */
    public static function isAnonymous(array $server, array $cookies): bool
    {
        if (($server['HTTP_COOKIE'] ?? '') !== '' || $cookies) return false; // guard: cookie
        foreach (['HTTP_AUTHORIZATION', 'REDIRECT_HTTP_AUTHORIZATION', 'PHP_AUTH_USER', 'PHP_AUTH_DIGEST'] as $key) {
            if (($server[$key] ?? '') !== '') return false; // guard: authorization
        }
        return true;
    }

    /**
     * True when only part of the page is asked for. The web server cuts the
     * piece out after PHP has finished, so a marked reply could leave here as
     * a fragment with nothing in this plugin able to tell. (Apache also still
     * obeys Request-Range, an old spelling.)
     */
    public static function wantsPart(array $server): bool
    {
        return isset($server['HTTP_RANGE']) || isset($server['HTTP_REQUEST_RANGE']); // guard: part-of-page
    }

    /**
     * What kind of cacheable request this is, or null. Matched on the raw
     * request line, so an odd spelling of an address (encoded, doubled slash,
     * /index.php/, a query string) is never recognised. /index.php/... is left
     * out on purpose: the uptime monitors use it, and must reach this server.
     */
    public static function kind(string $method, string $uri, string $journalPath): ?string
    {
        if (!in_array($method, ['GET', 'HEAD'], true)) return null; // guard: method
        if ($journalPath === '') {
            return null;
        }
        $j = '/' . preg_quote($journalPath, '~');
        if (preg_match("~^{$j}/(?:index|issue/archive(?:/\\d+)?|issue/view/\\d+|article/view/\\d+)\\z~", $uri)) {
            return self::PAGE;
        }
        if (preg_match("~^{$j}/citationstylelanguage/(?:get|download)/[a-z0-9-]+\\?submissionId=\\d+&publicationId=\\d+(?:&issueId=\\d+)?(?:&return=json)?\\z~", $uri)) {
            return self::CITATION;
        }
        if (preg_match("~^{$j}/(?:article|issue)/(?:view|download)/\\d+/\\d+\\z~", $uri)) {
            return self::GALLEY;
        }
        return null;
    }

    /** True when $location is exactly OJS's "sign in, then come back to $uri" and nothing more. */
    public static function isSignInRedirect(string $location, string $uri, string $baseUrl, string $journalPath): bool
    {
        [$target, $query] = array_pad(explode('?', $location, 2), 2, '');
        if ($target !== rtrim($baseUrl, '/') . "/{$journalPath}/login") return false; // guard: redirect-target
        parse_str($query, $params);
        if (($params['source'] ?? null) !== $uri) return false; // guard: redirect-source
        $message = $params['loginMessage'] ?? 'none';
        return is_string($message) && preg_match('/^[A-Za-z.]+\z/', $message) === 1
            && array_diff(array_keys($params), ['source', 'loginMessage']) === [];
    }

    /**
     * The body to send when the reply may be kept by a shared cache, or null
     * when it may not (the caller then sends OJS's own reply untouched).
     *
     * @param string[] $headers       "Name: value" lines about to be sent
     * @param string   $sessionCookie the session cookie's name
     * @param string[] $secrets       this visitor's session id and form token
     */
    public static function shareable(string $kind, int $status, array $headers, string $body, string $sessionCookie, array $secrets): ?string
    {
        if ($status !== ($kind === self::GALLEY ? 302 : 200)) return null; // guard: status
        $type = '';
        foreach ($headers as $line) {
            [$name, $value] = array_map('trim', array_pad(explode(':', $line, 2), 2, ''));
            $name = strtolower($name);
            // OJS picks some requests to do background work after the reply
            // (scheduled tasks once a minute, queued jobs). It then sends the
            // length first and tells the connection to close. Taking anything
            // out after that would leave the visitor waiting for bytes that
            // never come, so such a reply goes as OJS made it, unmarked.
            if (in_array($name, ['content-length', 'content-encoding', 'connection'], true)) return null; // guard: background-work
            if ($name === 'content-type') {
                $type = strtolower($value);
            } elseif ($name === 'set-cookie') {
                [$cookie, $rest] = array_pad(explode('=', $value, 2), 2, '');
                // The session cookie is ours to drop. Anybody else's means
                // something here is personal in a way this plugin doesn't know.
                if ($cookie !== $sessionCookie) return null; // guard: foreign-cookie
                $secrets[] = rawurldecode(explode(';', $rest, 2)[0]);
            }
        }

        if ($kind === self::GALLEY) {
            // A redirect has no body. A body here would be a file.
            if ($body !== '') return null; // guard: galley-body
        } elseif ($kind === self::PAGE) {
            if (!str_starts_with($type, 'text/html') || !str_ends_with(rtrim($body), '</html>')) return null; // guard: whole-page
            // OJS puts the session's form token in every page's <head>. Its
            // only readers are forms and the editorial screens, neither of
            // which is on the pages listed in kind().
            $body = preg_replace('~[ \t]*<meta name="csrf-token" content="[^"<>]*"\s*/?>\R?~', '', $body); // guard: strip-token
        } elseif ($body === '') {
            return null;
        }

        if (!is_string($body)) {
            return null;
        }
        if (stripos($body, 'csrf') !== false) return null; // guard: token-by-name
        foreach ($secrets as $secret) {
            if (is_string($secret) && $secret !== '' && str_contains($body, $secret)) return null; // guard: token-by-value
        }
        return $body;
    }

    /**
     * Read by Cloudflare alone, which acts on it and does not pass it on.
     * Browsers keep getting `Cache-Control: no-store`, so nobody's own browser
     * shows them a signed-out copy after they sign in.
     */
    public static function edgeHeader(): string
    {
        return 'Cloudflare-CDN-Cache-Control: public, max-age=' . self::LIFETIME . ', stale-while-revalidate=60, stale-if-error=' . self::LIFETIME;
    }
}
