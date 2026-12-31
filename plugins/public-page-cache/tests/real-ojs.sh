#!/bin/bash
# Checks the plugin inside a real OJS: the journal's own image on a throwaway
# database (its own compose project, made-up passwords, the sample issues),
# then real-ojs.py over HTTP. Run in CI (.github/workflows/public-page-cache.yml)
# or on a machine with Docker and NO journal stack up. Never point it at a
# server: it starts everything it talks to.
#
#   plugins/public-page-cache/tests/real-ojs.sh
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2

PROJECT=ojs-page-cache
ENV_FILE=$(mktemp)
RULES=plugins/public-page-cache/PublicPageRules.php
TMPL=docker/ojs/config.inc.php.tmpl

if [ -n "$(docker ps -q --filter label=com.docker.compose.service=ojs)" ]; then
  echo "A journal stack is already running here; stop it first." >&2
  exit 2
fi

# Every variable the compose files name gets a placeholder; the ones the
# journal uses get working throwaway values. The address is https, as on the
# live site, where a proxy in front of OJS ends the encryption.
PASS=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
export READER_PASSWORD=$PASS
{
  grep -ohE '\$\{[A-Z0-9_]+:\?' docker-compose.yml docker-compose.staging.yml |
    tr -d '${:?' | sort -u | sed 's/$/=unused/'
  cat <<VARS
OJS_DB_HOST=ojs-db
OJS_DB_USER=ojs
OJS_DB_NAME=ojs
OJS_DB_PASSWORD=$PASS
OJS_DB_ROOT_PASSWORD=$PASS
OJS_ADMIN_USER=admin
OJS_ADMIN_PASSWORD=$PASS
OJS_ADMIN_EMAIL=admin@test.invalid
OJS_BASE_URL=https://journal.test
OJS_TIMEZONE=Europe/London
OJS_API_KEY_SECRET=$PASS
OJS_SMTP_ENABLED=Off
OJS_JOURNAL_PATH=ea
OJS_JOURNAL_NAME=Test Journal
OJS_JOURNAL_ACRONYM=TJ
OJS_JOURNAL_CONTACT_NAME=Test Contact
OJS_JOURNAL_CONTACT_EMAIL=contact@test.invalid
OJS_JOURNAL_PUBLISHER=Test Publisher
OJS_JOURNAL_COUNTRY=GB
OJS_SUB_TYPES=Membership:50
OJS_PURCHASE_ARTICLE_FEE=3
OJS_PURCHASE_ISSUE_FEE=25
WPOJS_WP_MEMBER_URL=https://society.test
QA_NOSUB_PASSWORD=$PASS
QA_SUB_PASSWORD=$PASS
VARS
} > "$ENV_FILE"
dc() { docker compose -p "$PROJECT" --env-file "$ENV_FILE" -f docker-compose.yml -f docker-compose.staging.yml "$@"; }

MADE_NET=""
docker network inspect sea-net >/dev/null 2>&1 || { docker network create sea-net >/dev/null && MADE_NET=1; }
RULES_KEPT=$(mktemp)
TMPL_KEPT=$(mktemp)
cleanup() {
  # An empty copy was never taken: leave the file alone.
  [ -s "$RULES_KEPT" ] && cat "$RULES_KEPT" > "$RULES"
  [ -s "$TMPL_KEPT" ] && cat "$TMPL_KEPT" > "$TMPL"
  rm -f "$RULES_KEPT" "$TMPL_KEPT"
  dc down -v >/dev/null 2>&1
  [ -n "$MADE_NET" ] && docker network rm sea-net >/dev/null 2>&1
  rm -f "$ENV_FILE"
}
trap cleanup EXIT

# The two files this test edits are copied only now, with the restore in place.
cp "$RULES" "$RULES_KEPT" && cp "$TMPL" "$TMPL_KEPT" || exit 1
# Our config turns OJS's web task runner off; this test turns it back on, so
# that OJS also picks requests for scheduled tasks, as a default install does.
sed 's/^task_runner = Off$/task_runner = On/' "$TMPL_KEPT" > "$TMPL"

dc up -d --build ojs ojs-db || { echo "The stack did not start." >&2; exit 1; }
OJS=$(dc ps -q ojs)
echo "Waiting for OJS to install..."
for _ in $(seq 1 90); do
  logs=$(docker logs "$OJS" 2>&1)
  [[ $logs == *"OJS install complete"* || $logs == *"install may have failed"* ]] && break
  sleep 5
done
[[ $logs == *"OJS install complete"* ]] || { tail -30 <<<"$logs"; echo "OJS did not install." >&2; exit 1; }

docker exec "$OJS" mkdir -p /data/sample-issues &&
  docker cp fixtures/sample-issues/. "$OJS:/data/sample-issues/" || exit 1
docker exec "$OJS" bash /scripts/ojs/setup-ojs.sh --with-sample-data > /tmp/setup.log 2>&1 ||
  { tail -40 /tmp/setup.log; echo "OJS setup failed." >&2; exit 1; }

# OJS's installer narrows the config to the host it was run from (localhost).
# The next start writes the real one again, so start it as a server would.
restart() {
  docker restart "$OJS" >/dev/null
  for _ in $(seq 1 60); do
    up=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: journal.test' -H 'X-Forwarded-Proto: https' http://127.0.0.1:8081/ea/login)
    [ "$up" = 200 ] && return
    sleep 2
  done
  docker logs --tail 30 "$OJS" 2>&1 | cut -c1-600
  echo "OJS did not come back: $up" >&2
  exit 1
}
restart

# shellcheck disable=SC2016
sql() { docker exec -i "$OJS" sh -c 'mariadb --skip-ssl -N -h"$OJS_DB_HOST" -u"$OJS_DB_USER" -p"$OJS_DB_PASSWORD" "$OJS_DB_NAME"'; }
export -f sql
export OJS
python3 plugins/public-page-cache/tests/real-ojs.py http://127.0.0.1:8081
status=$?

echo "--- The background-work checks again, with that protection taken out: they must fail"
grep -v 'guard: background-work' "$RULES_KEPT" > "$RULES"
restart
without=$(python3 plugins/public-page-cache/tests/real-ojs.py http://127.0.0.1:8081 background)
echo "$without" | sed 's/  FAIL /  (expected) /'
if [[ $without == *"FAIL"*"cut short"* ]]; then
  echo "ok: without the protection the pages are cut short, and the checks say so"
else
  echo "FAIL: the checks did not notice"
  status=1
fi
cat "$RULES_KEPT" > "$RULES"
echo "--- What the plugin wrote to the error log"
docker logs "$OJS" 2>&1 | grep -i publicPageCache | sort | uniq -c | head
if [ "$status" != 0 ]; then
  echo "--- The last errors"
  docker logs "$OJS" 2>&1 | grep -iE 'error|fatal' | tail -20 | cut -c1-600
fi
exit $status
