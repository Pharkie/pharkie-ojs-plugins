<?php

/**
 * A stand-in for OJS 3.5.0-7 under `php -S`, for edge-test.php. It runs the
 * REAL plugin class and copies the order OJS does things in, read from its
 * source: Dispatcher::dispatch hook, then TemplateManager::display hook,
 * content-type, `cache-control: no-store`, session cookie, page
 * (PKPTemplateManager::display); or Request::redirect hook, cookie, Location,
 * exit (PKPRequest::redirectUrl). It is NOT OJS: docs/public-page-cache.md
 * says what that leaves unproved.
 *
 * The visitor is read from the cookie, the scenario from $STAND_IN_STATE.
 */

namespace PKP\plugins {
    class Hook
    {
        const CONTINUE = false;
        const SEQUENCE_LAST = 768;
        public static array $hooks = [];
        public static function add($name, $cb, $seq = 256) { self::$hooks[$name][] = $cb; }
        public static function call($name, $args) { foreach (self::$hooks[$name] ?? [] as $cb) { $cb($name, $args); } }
    }
    class GenericPlugin
    {
        // As in PKP\plugins\Plugin: a private property of the same name in the
        // plugin is a fatal error on every page, enabled or not.
        public $pluginPath;
        public $pluginCategory;
        public $request;
        public function register($c, $p, $m = null) { return true; }
        public function getEnabled() { return $GLOBALS['state']['enabled'] ?? true; }
    }
}
namespace PKP\config {
    class Config
    {
        public static function getVar($s, $k, $d = null)
        {
            return ['base_url' => getenv('STAND_IN_BASE'), 'session_cookie_name' => 'OJSSID'][$k] ?? $d;
        }
    }
}
namespace Illuminate\Support\Facades {
    class DB
    {
        public static function table($t) { return new self(); }
        public function join(...$a) { return $this; }
        public function where(...$a) { return $this; }
        public function exists() { return $GLOBALS['state']['institution'] ?? $GLOBALS['state']['institutionElsewhere'] ?? false; }
    }
}
namespace APP\core { class Application {} }
namespace APP\submission { class Submission { const ARTICLE_ACCESS_OPEN = 1; } }
namespace APP\issue { class IssueAction { public function subscriptionRequired($i, $j) { return $i['required']; } } }

namespace {
    use PKP\plugins\Hook;

    $dir = getenv('PLUGIN_DIR') ?: dirname(__DIR__);
    require $dir . '/PublicPageRules.php';
    require $dir . '/PublicPageCachePlugin.php';

    $state = json_decode((string) @file_get_contents(getenv('STAND_IN_STATE')), true) ?: [];
    file_put_contents(getenv('STAND_IN_STATE') . '.hits', $_SERVER['REQUEST_METHOD'] . ' ' . $_SERVER['REQUEST_URI'] . "\n", FILE_APPEND);

    class Visitor
    {
        public string $session; public string $token; public ?string $user = null;
        public function getContext() { return $this; }
        public function getPath() { return 'ea'; }
        public function getId() { return 1; }
        public function getSupportedLocales() { return $GLOBALS['state']['locales'] ?? ['en']; }
        public function getBaseUrl() { return 'http://' . ($_SERVER['HTTP_X_FORWARDED_HOST'] ?? $_SERVER['HTTP_HOST']); }
        public function getUser() { return $this->user; }
        public function getSession() { return new class($this) {
            public function __construct(private $v) {}
            public function getId() { return $this->v->session; }
            public function token() { return $this->v->token; }
        }; }
    }
    $v = new Visitor();
    // A signed-in reader is known by a session cookie or by "remember me" alone.
    $who = $_COOKIE['OJSSID'] ?? $_COOKIE['remember_web_1'] ?? '';
    $v->user = str_starts_with($who, 'reader-') ? 'Name-of-' . $who : null;
    if (!in_array($_SERVER['HTTP_AUTHORIZATION'] ?? '', ['', 'Bearer unknown'], true)) { $v->user = 'Name-of-api-user'; }
    $v->session = $who ?: 'sess' . bin2hex(random_bytes(12));
    $v->token = 'tok' . bin2hex(random_bytes(12));

    $sendCookies = function () use ($v, $state) {
        header('Set-Cookie: OJSSID=' . $v->session . '; path=/; httponly', false);
        if ($state['foreignCookie'] ?? false) { header('Set-Cookie: basket=mine; path=/', false); }
    };
    $display = function (string $main, array $vars) use ($v, $sendCookies, $state) {
        $tm = new class($vars) { public function __construct(private $x) {} public function getTemplateVars($k) { return $this->x[$k] ?? null; } };
        $t = 'x'; $o = null;
        Hook::call('TemplateManager::display', [$tm, &$t, &$o]);
        header('content-type: text/html; charset=utf-8');
        header('cache-control: no-store');
        $sendCookies();
        echo "<!DOCTYPE html>\n<html><head>\n<title>t</title>\n<meta name=\"csrf-token\" content=\"{$v->token}\" />\n</head><body>";
        if ($state['tokenInForm'] ?? false) { echo '<input type="hidden" name="csrfToken" value="' . $v->token . '">'; }
        if ($state['tokenInScript'] ?? false) { echo "<script>var t='{$v->token}';</script>"; }
        if ($state['sessionInLink'] ?? false) { echo "<a href='?s={$v->session}'>x</a>"; }
        echo '<nav>' . ($v->user ?? 'Login') . "</nav>{$main}";
        if ($state['flushEarly'] ?? false) { ob_flush(); }
        if ($state['fatal'] ?? false) { exit; }
        echo "</body></html>\n";
        if ($state['signedInLate'] ?? false) { $v->user = 'Name-of-late'; }
    };
    $redirect = function (string $url) use ($sendCookies) {
        Hook::call('Request::redirect', [&$url]);
        $sendCookies();
        header('Location: ' . $url);
        exit;
    };

    // PKPContainer::flushOutputBuffer(), which OJS calls at shutdown when it has
    // picked this request for scheduled tasks or queued jobs.
    if ($state['backgroundWork'] ?? false) {
        register_shutdown_function(function () {
            header('Connection: close');
            header('Content-Encoding: none');
            if (ob_get_length() > 0) { header('Content-Length: ' . ob_get_length()); }
            while (ob_get_level() > 0) { ob_end_flush(); }
            flush();
        });
    }

    (new APP\plugins\generic\publicPageCache\PublicPageCachePlugin())->register('generic', '');
    Hook::call('Dispatcher::dispatch', [$v]);

    $path = parse_url('http://x' . $_SERVER['REQUEST_URI'], PHP_URL_PATH);
    $base = $v->getBaseUrl();
    $paywalled = fn ($id) => $id !== '100'; // article 100 is open access, everything else is not
    $entitled = $v->user !== null || ($state['institution'] ?? false) || ($state['oddRule'] ?? false);
    if (preg_match('~/article/(?:view|download)/(\d+)/\d+$~', $path, $m)) {
        if ($paywalled($m[1]) && !$entitled) {
            $extra = $state['redirectExtra'] ?? '';
            $redirect(($state['redirectTo'] ?? "{$base}/ea/login") . '?source=' . rawurlencode($state['redirectSource'] ?? $_SERVER['REQUEST_URI']) . '&loginMessage=payment.loginRequired.forArticle' . $extra);
        }
        header('content-type: application/pdf');
        $sendCookies();
        echo '%PDF SUBSCRIBER-FILE';
    } elseif (preg_match('~/article/view/(\d+)$~', $path, $m)) {
        if ($m[1] === '404') { http_response_code(404); $display('gone', []); exit; }
        $open = !$paywalled($m[1]);
        $access = $open || $entitled;
        $display($access ? ($open ? 'OPEN-TEXT' : 'SUBSCRIBER-TEXT') : 'please log in', [
            'hasAccess' => $access, 'issue' => ['required' => true],
            'publication' => new class($open) { public function __construct(private $o) {} public function getData($k) { return $this->o ? 1 : 0; } },
        ]);
    } elseif (str_contains($path, '/citationstylelanguage/')) {
        header('content-type: application/x-bibtex');
        echo '@article{x}';
    } else {
        $display('welcome', []);
    }
}
