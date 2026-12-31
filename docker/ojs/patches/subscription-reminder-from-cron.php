<?php
/**
 * Patch: subscription expiry reminders can be sent from cron.
 *
 * InstitutionalSubscriptionDAO reads the current journal from the web request
 * to pick a fallback locale. From the command line there is none, so the
 * SubscriptionExpiryReminder task throws ("getPrimaryLocale() on null") while
 * gathering subscriptions, before it sends anything, for every journal with a
 * reminder switched on. Only OJS's web task runner could send them, and our
 * config turns that off ([schedule] task_runner). Fall back to the current
 * locale when there is no journal.
 */

$file = '/var/www/html/classes/subscription/InstitutionalSubscriptionDAO.php';
$php = file_get_contents($file);
if ($php === false) {
    fwrite(STDERR, "subscription-reminder-from-cron patch: cannot read $file\n");
    exit(1);
}

$old = '$primaryLocale = $journal->getPrimaryLocale();
        return [
            \'name\', $locale,';
$new = '$primaryLocale = $journal?->getPrimaryLocale() ?? $locale;
        return [
            \'name\', $locale,';

if (str_contains($php, $new)) {
    echo "subscription-reminder-from-cron patch: already applied\n";
    exit(0);
}
$php = str_replace($old, $new, $php, $count);
if ($count !== 1) {
    fwrite(STDERR, "subscription-reminder-from-cron patch: the lines it replaces are not in $file. Review the patch against this OJS release.\n");
    exit(1);
}
file_put_contents($file, $php);
echo "subscription-reminder-from-cron patch: applied\n";
