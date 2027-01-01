#!/bin/bash
# Tests that OJS's scheduled tasks have one runner, the container's cron: the
# rendered config turns the web runner off (on by default when unset), and
# the entrypoint still puts scheduler.php in root's crontab, on the hour (the
# daily and monthly tasks are due at 00:00), and that it runs as www-data.
#
#   docker/ojs/tests/schedule-once.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# The value of KEY in [SECTION] of the template, empty if unset
setting() {  # SECTION KEY
  awk -v s="[$1]" -v k="$2" '/^\[/ { in_s = ($0 == s) } in_s && $1 == k && $2 == "=" { print $3 }' \
    "$HERE/config.inc.php.tmpl"
}

[ "$(setting schedule task_runner)" = Off ] && ok "web task runner is off" || bad "[schedule] task_runner is not Off"
grep -q '^CRON_LINE="0 \* \* \* \* .*/usr/local/bin/ojs-scheduler-heartbeat\.sh"$' "$HERE/entrypoint.sh" \
  && ok "cron runs on the hour" || bad "no hourly cron line in entrypoint.sh"
grep -q '/usr/sbin/runuser -u www-data -- /usr/local/bin/php /var/www/html/lib/pkp/tools/scheduler\.php run' "$HERE/entrypoint.sh" \
  && ok "cron's script runs the scheduler as www-data" || bad "cron's script does not run scheduler.php as www-data"
grep -q '^echo "\$CRON_LINE" | crontab -$' "$HERE/entrypoint.sh" \
  && ok "the line is installed" || bad "the cron line is not installed"

[ "$fail" = 0 ] && echo PASS || { echo FAILED; exit 1; }
