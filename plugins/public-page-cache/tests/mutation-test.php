<?php

/**
 * Proves the tests notice when a protection goes. For each "guard:" line in
 * the plugin and each condition in cloudflare-rule.json, take it out of a
 * scratch copy and run edge-test.php, which must then fail.
 *
 *   php plugins/public-page-cache/tests/mutation-test.php
 */

$src = dirname(__DIR__);
$files = ['PublicPageRules.php', 'PublicPageCachePlugin.php', 'cloudflare-rule.json'];
$code = array_combine($files, array_map(fn ($f) => file_get_contents("{$src}/{$f}"), $files));

/** Run the tests against changed copies of the plugin's files; true when they pass. */
function passes(array $code): bool
{
    $dir = sys_get_temp_dir() . '/ppc-mutant-' . bin2hex(random_bytes(4));
    mkdir($dir);
    foreach ($code as $f => $text) { file_put_contents("{$dir}/{$f}", $text); }
    foreach (glob("{$dir}/*.php") as $f) {
        exec(escapeshellarg(PHP_BINARY) . ' -l ' . escapeshellarg($f) . ' 2>&1', $o, $bad);
        if ($bad) { fwrite(STDERR, "A mutant is not valid PHP, so it proves nothing:\n" . implode("\n", $o) . "\n"); exit(2); }
    }
    putenv("PLUGIN_DIR={$dir}");
    exec(escapeshellarg(PHP_BINARY) . ' ' . escapeshellarg(__DIR__ . '/edge-test.php') . ' 2>&1', $out, $status);
    array_map('unlink', glob("{$dir}/*"));
    rmdir($dir);
    if ($status !== 0 && !preg_match('/^\d+ FAILED$/m', implode("\n", $out))) {
        fwrite(STDERR, "The tests broke instead of failing:\n" . implode("\n", array_slice($out, -5)) . "\n");
        exit(2);
    }
    return $status === 0;
}

// How each guard is taken out, where deleting its line is not enough.
$instead = [
    'one-language' => '|| false',
    'base-url' => 'return true;',
    'institutions' => '->exists() && false;',
    'signed-in-late' => 'if (!$whole || headers_sent() || !$this->isOpenToAll()) {',
    'open-to-all' => '|| true;',
    'part-of-page' => 'return false;',
];

$edits = [];
foreach (['PublicPageRules.php', 'PublicPageCachePlugin.php'] as $f) {
    preg_match_all('~^([ \t]*)(.*)// guard: ([a-z-]+)$~m', $code[$f], $m, PREG_SET_ORDER);
    foreach ($m as [$line, $indent, , $name]) {
        $edits["{$name} ({$f})"] = [$f, $line, $indent . ($instead[$name] ?? '')];
    }
}
foreach ([
    'rule: visitors with a cookie' => ['not (len(http.cookie) > 0) and ', ''],
    'rule: purging one address' => [' \"PURGE\"', ''],
    'rule: API keys' => ['not (len(http.request.headers[\"authorization\"]) > 0) and ', ''],
    'rule: keep only marked replies' => ['"bypass_by_default"', '"override_origin"'],
] as $name => [$from, $to]) {
    $edits[$name] = ['cloudflare-rule.json', $from, $to];
}

if (!passes($code)) { fwrite(STDERR, "The tests fail before anything is taken out\n"); exit(2); }
$missed = 0;
foreach ($edits as $name => [$f, $from, $to]) {
    if (substr_count($code[$f], $from) !== 1) { fwrite(STDERR, "{$name}: could not find the line to take out\n"); exit(2); }
    $noticed = !passes([$f => str_replace($from, $to, $code[$f])] + $code);
    $missed += $noticed ? 0 : 1;
    echo $noticed ? "  ok   without {$name}: the tests fail\n" : "  FAIL without {$name}: the tests still pass\n";
}
echo $missed ? "\n{$missed} NOT NOTICED\n" : "\nAll " . count($edits) . " protections are tested\n";
exit($missed ? 1 : 0);
