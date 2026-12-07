<?php
/**
 * Patch: Editorial History page wording (en locale).
 *
 * "Editorial History Page" -> "Editorial History"
 * "This section lists past contributors." -> "This section lists past and present editors."
 *
 * Was a sed in setup-ojs.sh, which edited the code in the ojs_data volume and
 * was lost whenever new OJS code reached it. As a patch it is in the image.
 */

$file = '/var/www/html/lib/pkp/locale/en/common.po';
$po = file_get_contents($file);
if ($po === false) {
    fwrite(STDERR, "editorial-history-locale patch: cannot read $file\n");
    exit(1);
}

$replacements = [
    "msgid \"common.editorialHistory.page\"\nmsgstr \"Editorial History Page\"\n"
        => "msgid \"common.editorialHistory.page\"\nmsgstr \"Editorial History\"\n",
    "msgid \"common.editorialHistory.page.description\"\nmsgstr \"This section lists past contributors.\"\n"
        => "msgid \"common.editorialHistory.page.description\"\nmsgstr \"This section lists past and present editors.\"\n",
];

$changed = false;
foreach ($replacements as $old => $new) {
    if (strpos($po, $old) !== false) {
        $po = str_replace($old, $new, $po);
        $changed = true;
    } elseif (strpos($po, $new) === false) {
        fwrite(STDERR, "editorial-history-locale patch: target not found in $file. Review the patch against this OJS release.\n");
        exit(1);
    }
}

if ($changed) {
    file_put_contents($file, $po);
    echo "editorial-history-locale patch: applied\n";
} else {
    echo "editorial-history-locale patch: already applied\n";
}
