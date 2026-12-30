<?php

/**
 * Who can be given whose page? Runs the real plugin in the OJS stand-in
 * behind a small model of Cloudflare's cache that obeys the real rule
 * (cloudflare-rule.json), and sends visitors through it.
 *
 *   php plugins/public-page-cache/tests/edge-test.php
 *
 * The model keeps a reply only as Cloudflare documents for this rule's mode:
 * the rule matched, the reply names a lifetime in Cloudflare-CDN-Cache-Control,
 * and it carries no Set-Cookie. Asked for part of a page it has, it cuts the
 * part from its copy; asked for part of one it hasn't, it either fetches the
 * whole page or passes the request on (its documents say it "may" do the
 * first), so both are tried. PLUGIN_DIR points it at another copy of the
 * plugin (mutation-test.php).
 */

const HOST = 'journal.existentialanalysis.org.uk';
$dir = getenv('PLUGIN_DIR') ?: dirname(__DIR__);
$failures = 0;
function check(string $name, bool $ok, $detail = ''): void
{
    global $failures;
    if (!$ok) { $failures++; }
    echo $ok ? "  ok   {$name}\n" : "  FAIL {$name} " . (is_string($detail) ? $detail : json_encode($detail)) . "\n";
}

// --- the stand-in -----------------------------------------------------------
$sock = stream_socket_server('tcp://127.0.0.1:0');
$addr = stream_socket_get_name($sock, false);
fclose($sock);
$stateFile = tempnam(sys_get_temp_dir(), 'ppc');
$proc = proc_open([PHP_BINARY, '-d', 'display_errors=0', '-d', 'log_errors=0', '-d', 'output_buffering=0', '-S', $addr, __DIR__ . '/ojs-stand-in.php'],
    [['file', '/dev/null', 'r'], ['file', '/dev/null', 'w'], ['file', '/dev/null', 'w']], $pipes, null,
    ['PLUGIN_DIR' => $dir, 'STAND_IN_STATE' => $stateFile, 'STAND_IN_BASE' => "http://{$addr}", 'PATH' => getenv('PATH')]);
register_shutdown_function(function () use ($proc, $stateFile) {
    proc_terminate($proc);
    @unlink($stateFile);
    @unlink("{$stateFile}.hits");
});
for ($i = 0; $i < 100 && !($c = @fsockopen('127.0.0.1', (int) explode(':', $addr)[1])); $i++) { usleep(50000); }
if (!$c) { fwrite(STDERR, "The stand-in did not start\n"); exit(2); }
fclose($c);

function state(array $s): void { file_put_contents($GLOBALS['stateFile'], json_encode($s)); $GLOBALS['edge'] = []; }

function origin(string $uri, array $headers, string $method): array
{
    $ctx = stream_context_create(['http' => ['method' => $method, 'ignore_errors' => true, 'follow_location' => 0,
        'header' => array_map(fn ($k, $v) => "{$k}: {$v}", array_keys($headers), $headers)]]);
    $f = fopen("http://{$GLOBALS['addr']}{$uri}", 'r', false, $ctx);
    $body = stream_get_contents($f);
    $lines = stream_get_meta_data($f)['wrapper_data'];
    $h = ['set-cookie' => []];
    foreach (array_slice($lines, 1) as $l) {
        [$k, $v] = explode(':', $l, 2);
        strtolower($k) === 'set-cookie' ? $h['set-cookie'][] = trim($v) : $h[strtolower($k)] = trim($v);
    }
    $r = ['status' => (int) explode(' ', $lines[0])[1], 'headers' => $h, 'body' => $body];
    $asked = array_change_key_case($headers);
    return part($r, $asked['range'] ?? $asked['request-range'] ?? ''); // as Apache does, after PHP
}
function part(array $r, string $range): array
{
    if ($r['status'] === 200 && preg_match('/^bytes=(\d+)-(\d+)$/', $range, $m)) {
        $r['status'] = 206;
        $r['body'] = substr($r['body'], (int) $m[1], $m[2] - $m[1] + 1);
    }
    return $r;
}

// --- the edge ---------------------------------------------------------------
/** Translate the rule's expression (the few operators it uses) to PHP, refusing anything else. */
function compileRule(string $e): string
{
    $strings = [];
    $e = preg_replace_callback('/"[^"]*"/', function ($m) use (&$strings) { $strings[] = $m[0]; return '#' . (count($strings) - 1) . '#'; }, $e);
    $e = preg_replace_callback('/([a-z.]+) in \{([^}]*)\}/', fn ($m) => "in_array({$m[1]}, [" . str_replace(' ', ',', $m[2]) . '], true)', $e);
    $e = preg_replace(['/http\.request\.headers\[(#\d+#)\]/', '/http\.request\.uri\.path/', '/http\.request\.method/', '/http\.host/', '/http\.cookie/', '/\blen\(/', '/\bstarts_with\(/', '/ eq /', '/ and /', '/ or /', '/\bnot \(/'],
        ['$r["headers"][$1]', '$r["path"]', '$r["method"]', '$r["host"]', '$r["cookie"]', 'strlen(', 'str_starts_with(', ' === ', ' && ', ' || ', '!('], $e);
    if (preg_match('/\b(not|and|or|eq|http)\b/', $e)) { throw new Exception("Rule not understood: {$e}"); }
    $e = preg_replace('/(\$r\["headers"\]\[#\d+#\])/', '($1 ?? "")', $e);
    return preg_replace_callback('/#(\d+)#/', fn ($m) => $strings[$m[1]], $e);
}
$rule = json_decode(file_get_contents("{$dir}/cloudflare-rule.json"), true, 32, JSON_THROW_ON_ERROR);
$compiled = compileRule($rule['expression']);
$matches = eval("return fn (array \$r): bool => {$compiled};");
$edge = [];
$passRangeOn = false;

function visit(string $uri, array $headers = [], string $method = 'GET'): array
{
    global $edge, $matches, $passRangeOn;
    $lower = array_change_key_case($headers);
    $eligible = $matches(['host' => HOST, 'method' => $method, 'path' => explode('?', $uri)[0], 'cookie' => $lower['cookie'] ?? '', 'headers' => $lower]);
    $range = $lower['range'] ?? '';
    if ($eligible && isset($edge[$uri])) { return part($edge[$uri], $range) + ['hit' => true]; }
    if ($eligible && !$passRangeOn) { unset($headers['Range']); }
    $r = origin($uri, $headers, $method);
    if ($eligible && preg_match('/max-age=[1-9]/', $r['headers']['cloudflare-cdn-cache-control'] ?? '') && !$r['headers']['set-cookie']) { $edge[$uri] = $r; }
    return part($r, $range) + ['hit' => false];
}
function clean(array $r): bool { return !$r['headers']['set-cookie'] && !preg_match('/csrf|tok[0-9a-f]{24}|sess[0-9a-f]{24}|Name-of-/', $r['body'] . json_encode($r['headers'])); }

$reader = ['Cookie' => 'OJSSID=reader-ann'];
$remembered = ['Cookie' => 'remember_web_1=reader-bob'];
$pages = ['/ea/index', '/ea/issue/archive', '/ea/issue/archive/2', '/ea/issue/view/412', '/ea/article/view/100', '/ea/article/view/200'];

echo "The rule itself\n";
$p = $rule['action_parameters'];
check('keeps only what the journal marks', $p['edge_ttl'] === ['mode' => 'bypass_by_default'], $p);
check('sets no lifetime of its own (that would make Cloudflare drop cookies and keep anything)', !isset($p['edge_ttl']['default'], $p['edge_ttl']['status_code_ttl']));
check('covers Cloudflare\'s own purge requests (without PURGE, purging one address does nothing)', $matches(['host' => HOST, 'method' => 'PURGE', 'path' => '/ea/index', 'cookie' => '', 'headers' => []]));
check('leaves the browser header alone', $p['browser_ttl'] === ['mode' => 'respect_origin']);

echo "Signed-out visitors share a copy with nothing of anybody's in it\n";
state([]);
foreach ($pages as $u) {
    $a = visit($u); $b = visit($u);
    check("{$u}: second visitor served from Cloudflare", !$a['hit'] && $b['hit']);
    check("{$u}: no cookie, session, token or name kept", clean($edge[$u] ?? $a) && isset($edge[$u]));
    check("{$u}: browsers still told no-store", ($b['headers']['cache-control'] ?? '') === 'no-store');
}
foreach (['download/ris?submissionId=8500&publicationId=18040&issueId=412', 'get/apa?submissionId=8500&publicationId=18040&issueId=412&return=json'] as $q) {
    visit("/ea/citationstylelanguage/{$q}");
    check("citation {$q} is shared", visit("/ea/citationstylelanguage/{$q}")['hit']);
}
$r = visit('/ea/article/view/200/9'); $r2 = visit('/ea/article/view/200/9');
check('padlocked link: the redirect to sign in is shared, clean', $r['status'] === 302 && $r2['hit'] && clean($r2) && str_contains($r2['headers']['location'], 'source=%2Fea%2Farticle%2Fview%2F200%2F9'));

echo "A signed-in reader never gets a saved page, and theirs is never saved\n";
foreach (['session cookie' => $reader, 'remember-me cookie alone' => $remembered] as $how => $h) {
    state([]);
    visit('/ea/article/view/200');           // a signed-out copy now exists
    $r = visit('/ea/article/view/200', $h);
    check("{$how}: own page, own name, full text", !$r['hit'] && str_contains($r['body'], 'Name-of-') && str_contains($r['body'], 'SUBSCRIBER-TEXT'));
    check("{$how}: keeps the form token and cookie", str_contains($r['body'], 'csrf-token') && $r['headers']['set-cookie'] !== []);
    $r = visit('/ea/article/view/200');
    check("{$how}: next signed-out visitor sees neither", clean($r) && !str_contains($r['body'], 'SUBSCRIBER-TEXT'));
    state([]);
    foreach (array_merge($pages, ['/ea/article/view/200/9', '/ea/article/download/200/9']) as $u) { visit($u, $h); }
    check("{$how}: visiting first leaves nothing saved", $edge === [], array_keys($edge));
}
state([]);
$r = visit('/ea/article/view/200', ['Authorization' => 'Bearer x']);
visit('/ea/article/view/200');
$r2 = visit('/ea/article/view/200', ['Authorization' => 'Bearer x']);
check('API key holder: own page, before and after a copy exists', str_contains($r['body'], 'Name-of-api') && !$r2['hit'] && str_contains($r2['body'], 'Name-of-api'));

echo "Asking for part of a page never leaves a part as the saved copy\n";
$first = ['Range' => 'bytes=0-99'];
foreach ([false, true] as $passRangeOn) {
    $how = $passRangeOn ? 'Range passed on to us' : 'whole page fetched';
    state([]);
    $r = visit('/ea/article/view/200', $first);
    check("{$how}: the visitor gets the part", $r['status'] === 206 && strlen($r['body']) === 100, $r['status']);
    check($passRangeOn ? "{$how}: nothing saved" : "{$how}: the whole page saved", $passRangeOn ? $edge === [] : $edge['/ea/article/view/200']['status'] === 200);
    $r = visit('/ea/article/view/200');
    check("{$how}: the next visitor gets the whole page", $r['status'] === 200 && str_ends_with(rtrim($r['body']), '</html>'));
    $r = visit('/ea/article/view/200', $first);
    check("{$how}: a part of a saved page comes from Cloudflare", $r['hit'] && $r['status'] === 206);
}
$passRangeOn = false;

echo "OJS picks the request for background work after the reply\n";
state(['backgroundWork' => true]);
foreach (['/ea/index', '/ea/article/view/200', '/ea/citationstylelanguage/get/apa?submissionId=8500&publicationId=18040', '/ea/article/view/200/9'] as $u) {
    $r = visit($u);
    $length = $r['headers']['content-length'] ?? null;
    check("{$u}: as long as it says it is", $length === null ? $r['body'] === '' : (int) $length === strlen($r['body']), [$length, strlen($r['body'])]);
    check("{$u}: not marked, not saved", !isset($r['headers']['cloudflare-cdn-cache-control']) && $edge === []);
}
$r = visit('/ea/index');
check('the page is OJS\'s own, cookie and token in place', $r['headers']['set-cookie'] && str_contains($r['body'], 'csrf-token'));
state([]);

echo "The journal alone is enough: it marks nothing for these, whatever Cloudflare's rule says\n";
$marked = fn (string $u, array $h = [], string $m = 'GET') => isset(origin($u, $h, $m)['headers']['cloudflare-cdn-cache-control']);
foreach (['session' => $reader, 'remember-me' => $remembered, 'any cookie at all' => ['Cookie' => 'x=1'], 'API key' => ['Authorization' => 'Bearer x'], 'API key OJS does not know' => ['Authorization' => 'Bearer unknown']] as $n => $h) {
    check("request with {$n}", !$marked('/ea/index', $h) && !$marked('/ea/article/view/100', $h));
}
foreach (['Range', 'Request-Range'] as $n) {
    check("part of a page ({$n})", !$marked('/ea/index', [$n => 'bytes=0-499']) && !$marked('/ea/article/view/200/9', [$n => 'bytes=0-499']));
}
check('POST', !$marked('/ea/index', [], 'POST'));
check('HEAD is treated as GET', $marked('/ea/index', [], 'HEAD'));
foreach (['/ea/login', '/ea/login?source=%2Fea', '/ea/user/register', '/ea/search', '/ea/search?query=x', '/ea/about/contact', '/ea/payment/plugin/StripePayment/return',
    '/ea/article/view/100?x=1', '/ea/index?apiToken=x', '//ea/index', '/index.php/ea/index', '/index.php/ea', '/other/index', '/ea/article/view/100/version/3', '/ea/oai?verb=Identify',
    '/ea/article/view/100.css', '/ea/article/view/%3100', '/ea/api/v1/submissions'] as $u) {
    check("not listed: {$u}", !$marked($u));
}
check('404', !$marked('/ea/article/view/404'));
check('an open-access file is not kept (files are left out altogether)', !$marked('/ea/article/download/100/9'));
check('forged host', !$marked('/ea/index', ['X-Forwarded-Host' => 'evil.example']));

echo "Replies that turn out personal\n";
foreach ([
    'institution' => ['/ea/article/view/200', 'readers let in by network address: nothing is shared'],
    'oddRule' => ['/ea/article/view/200', 'full text shown by a rule the plugin does not know'],
    'tokenInForm' => ['/ea/index', 'a form with a token'],
    'tokenInScript' => ['/ea/index', 'the token under another name'],
    'sessionInLink' => ['/ea/index', 'the session id in a link'],
    'foreignCookie' => ['/ea/index', "another plugin's cookie"],
    'signedInLate' => ['/ea/index', 'signed in while the page was being built'],
    'flushEarly' => ['/ea/index', 'a page sent in pieces'],
    'fatal' => ['/ea/index', 'half a page'],
] as $key => [$u, $name]) {
    state([$key => true]);
    $r = visit($u);
    check($name, $edge === [] && !isset($r['headers']['cloudflare-cdn-cache-control']) && str_contains($r['body'], 'csrf-token'));
}
state(['institutionElsewhere' => true]);
check('an institution exists, this visitor is outside it: still nothing shared, or its readers would get the log-in notice', !$marked('/ea/article/view/200') && !$marked('/ea/article/view/200/9'));
state(['institution' => true]);
check('institution: its files are not kept', !$marked('/ea/article/download/200/9'));
state(['locales' => ['en', 'fr']]);
check('two languages (the page could follow the browser)', !$marked('/ea/index'));
foreach (['redirectTo' => 'https://evil.example/ea/login', 'redirectSource' => '/ea/article/view/1/1', 'redirectExtra' => '&who=ann'] as $k => $x) {
    state([$k => $x]);
    check("redirect with a wrong {$k}", !$marked('/ea/article/view/200/9'));
}
state(['enabled' => false]);
$r = origin('/ea/index', [], 'GET');
check('switched off: OJS as it was', !isset($r['headers']['cloudflare-cdn-cache-control']) && $r['headers']['set-cookie'] && str_contains($r['body'], 'csrf-token'));

require "{$dir}/PublicPageRules.php";
$R = \APP\plugins\generic\publicPageCache\PublicPageRules::class;
echo "Belt and braces, on the rules directly\n";
check('a redirect with a body is refused', $R::shareable('galley', 302, [], '%PDF', 'OJSSID', []) === null);
check('a file on a full-text link is refused', $R::shareable('galley', 200, [], '', 'OJSSID', []) === null);
check('a page that is not HTML is refused', $R::shareable('page', 200, ['Content-Type: application/pdf'], '</html>', 'OJSSID', []) === null);
check('a form token that is not this visitor\'s own is refused', $R::shareable('page', 200, ['Content-Type: text/html'], '<input name="csrfToken" value="zzz"></html>', 'OJSSID', []) === null);
check('a new session cookie value in the page is refused', $R::shareable('page', 200, ['Content-Type: text/html', 'Set-Cookie: OJSSID=abc%2Fd; path=/'], 'abc/d</html>', 'OJSSID', []) === null);

echo $failures ? "\n{$failures} FAILED\n" : "\nAll passed\n";
exit($failures ? 1 : 0);
