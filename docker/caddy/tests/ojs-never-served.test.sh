#!/bin/bash
# Tests docker/caddy/conf.d/ojs.caddy against the local stack's OJS: the
# files that must never be served answer 404 through Caddy, and everything a
# reader or an editor loads still answers 200.
#
#   docker/caddy/tests/ojs-never-served.test.sh
#
# Needs the stack's OJS running with a journal at /ea and one issue with an
# article (docker compose up -d --build ojs ojs-db; scripts/ojs/setup-ojs.sh
# --with-sample-data). Starts a throwaway Caddy on the OJS container's network,
# with the real ojs.caddy (its certificate and log settings swapped for local
# ones, and stubs for the shared Caddyfile's two snippets), and
# removes it afterwards. Env: OJS_CONTAINER (default: the compose `ojs`
# service), JOURNAL (default ea).
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2
JOURNAL=${JOURNAL:-ea}
OJS_CONTAINER=${OJS_CONTAINER:-$(docker compose ps -q ojs 2>/dev/null | head -1)}
[ -n "$OJS_CONTAINER" ] || { echo "No running ojs container: start the stack first." >&2; exit 2; }
NET=$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$OJS_CONTAINER" | awk '{print $1}')
OJS_IP=$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" "$OJS_CONTAINER")

WORK=$(mktemp -d); NAME=ojs-caddy-test-$$
trap 'docker rm -f "$NAME" >/dev/null 2>&1; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/log"; chmod 777 "$WORK/log"
python3 - "$OJS_IP" "$WORK/Caddyfile" <<'PY'
import re, sys
ip, out = sys.argv[1:3]
s = open("docker/caddy/conf.d/ojs.caddy").read()
s = re.sub(r"\n\ttls \{.*?\n\t\}\n", "\n", s, count=1, flags=re.S)   # certificate: none locally
s = s.replace("{$CADDY_OJS_DOMAIN}", "http://:8088").replace("ojs:80", ip + ":80")
open(out, "w").write("{\n\tauto_https off\n\torder respond first\n}\n(cloudflare_origin_only) {\n}\n(journal_sync_api_lock) {\n}\n" + s)
PY
docker run -d --name "$NAME" --network "$NET" -p 127.0.0.1:18088:8088 \
  -v "$WORK/Caddyfile":/etc/caddy/Caddyfile:ro -v "$WORK/log":/var/log/caddy \
  caddy:2.11.9-alpine >/dev/null || exit 2
for _ in $(seq 1 30); do command curl -s -o /dev/null http://127.0.0.1:18088/ && break; sleep 1; done

BASE=http://127.0.0.1:18088
fail=0
# The Host OJS allows (config allowed_hosts), as the browser would send it.
curl() { command curl -H 'Host: localhost:8081' "$@"; }
code() { curl -s -o /dev/null --path-as-is -w '%{http_code}' "$BASE$1"; }
expect() { # expect <status> <path>
  local got; got=$(code "$2")
  if [ "$got" = "$1" ]; then echo "ok   $1 $2"; else echo "FAIL want $1 got $got  $2"; fail=1; fi
}

echo "-- the config, through Caddy and direct"
expect 404 /config.inc.php
expect 404 /config.TEMPLATE.inc.php
direct=$(docker exec "$OJS_CONTAINER" curl -s -H 'Host: localhost' -w '|%{http_code}|%{size_download}' http://localhost/config.inc.php)
body_size=${direct##*|}; direct_code=${direct%|*}; direct_code=${direct_code##*|}
if [ "$direct_code" = 200 ] && [ "$body_size" -lt 64 ]; then
  echo "ok   direct to ojs: 200, $body_size bytes"
else echo "FAIL direct to ojs: $direct_code, $body_size bytes (want 200, under 64)"; fail=1; fi
rendered=$(docker exec "$OJS_CONTAINER" head -n 1 /var/www/html/config.inc.php)
[ "$rendered" = '; <?php exit; // DO NOT DELETE?>' ] \
  && echo "ok   rendered config line 1 is the guard" || { echo "FAIL rendered config line 1: $rendered"; fail=1; }

echo "-- never served"
for p in /CONFIG.INC.PHP /Config.Inc.Php /config%2Einc%2Ephp /%63onfig.inc.php //config.inc.php \
  /config.inc.php/x /./config.inc.php /index.php/../config.inc.php /ea/../config.inc.php \
  /.env /.git/config /.htaccess /.user.ini /%2Eenv /.well-known/../.env /public/.htaccess /public/x/.env \
  /dump.sql /x.bak /x.old /x.orig /x.swp /x.log /x.sh /x.tmpl /x.php~ /public/shell.php /public/x.sh \
  /composer.json /composer.lock /lib/pkp/composer.json /lib/pkp/composer.lock /package.json /README.md /SECURITY.md /vite.config.js \
  /cache/ /cache/t_compile/x /classes/core/Core.php /controllers/x /dbscripts/xml/install.xml /docs/x /jobs/x /registry/x /schemas/x /tools/x /templates/frontend/pages/index.tpl /locale/en/locale.po \
  /lib/pkp/classes/core/Core.inc.php /lib/pkp/templates/x /lib/pkp/locale/en/x /lib/pkp/xml/x \
  /plugins/generic/htmlArticleGalley/version.xml /plugins/themes/default/templates/x.tpl /plugins/generic/x/README.md \
  /CACHE/x /Classes/x /.github/x \
  /.well-known/.env /.well-known/x /.well-known/acme-challenge/.env /.well-known/acme-challenge/../../.env \
  /lib/pkp/lib/vendor/composer/installed.json /lib/pkp/lib/vendor/michelf/php-markdown/phpunit.xml.dist \
  /lib/pkp/lib/vendor/mpdf/mpdf/phpstan.neon /lib/pkp/lib/vendor/michelf/php-markdown/.travis.yml \
  /lib/pkp/xml/onixFilter.xsl /lib/pkp/xml/importexport.xsd /lib/pkp/templates/frontend/x.tpl; do
  expect 404 "$p"
done

echo "-- still served"
HOME_HTML=$(curl -s "$BASE/index.php/$JOURNAL")
ISSUE=$(printf '%s' "$(curl -s "$BASE/index.php/$JOURNAL/issue/archive")" | grep -o "issue/view/[0-9]*" | head -1)
ARTICLE=$(printf '%s' "$(curl -s "$BASE/index.php/$JOURNAL/issue/view/${ISSUE##*/}")" | grep -o "article/view/[0-9]*" | head -1)
[ -n "$ARTICLE" ] || { echo "FAIL no article found on the issue page"; fail=1; }
expect 200 /robots.txt
expect 200 /favicon.ico
expect 200 /index.php/$JOURNAL
expect 200 /$JOURNAL
expect 200 /$JOURNAL/issue/archive
expect 200 /index.php/$JOURNAL/$ARTICLE
expect 200 /$JOURNAL/$ARTICLE
expect 200 /index.php/$JOURNAL/search
expect 200 /index.php/$JOURNAL/login
expect 200 /templates/images/ojs_brand.png
expect 200 /lib/pkp/xml/oai2.xsl
expect 200 /index.php/$JOURNAL/oai
expect 200 /lib/pkp/templates/images/structure/workflow_current.png
# Not Caddy's refusal (an empty-bodied 404): OJS itself answered, whatever it said
reached_ojs() {
  local r; r=$(curl -s -o /dev/null --path-as-is -w '%{http_code} %{size_download}' "$BASE$1")
  if [ "${r% *}" != 404 ] || [ "${r#* }" -gt 0 ]; then echo "ok   reaches OJS ($r) $1"; else echo "FAIL refused by Caddy: $1"; fail=1; fi
}
reached_ojs "/index.php/$JOURNAL/user/activateUser/john.log/abc"
reached_ojs "/$JOURNAL/user/activateUser/john.log/abc"
reached_ojs /.well-known/acme-challenge/token123

# every asset the home page, the issue page, an article page and the login
# page link to, and the fonts and images their stylesheets load
assets() {
  grep -o -E '(src|href)="[^"]+"' | sed -E 's/^[a-z]+="//; s/"$//' \
    | grep -E '\.(css|js|png|jpe?g|gif|svg|ico|woff2?|ttf|eot)(\?|$)|\$\$\$call\$\$\$/page/page/css' \
    | sed -E 's#^https?://[^/]+##; s/&amp;/\&/g'
}
ALL=$( { printf '%s' "$HOME_HTML"; curl -s "$BASE/index.php/$JOURNAL/issue/view/${ISSUE##*/}"; curl -s "$BASE/index.php/$JOURNAL/$ARTICLE"; curl -s "$BASE/index.php/$JOURNAL/login"; } | assets | sort -u)
echo "($(printf '%s\n' "$ALL" | grep -c .) asset paths from the pages)"
CSSBODY=""
while IFS= read -r a; do
  [ -z "$a" ] && continue
  case "$a" in /*) ;; *) continue ;; esac
  expect 200 "$a"
  case "$a" in *.css*|*page/css*) CSSBODY="$CSSBODY$(curl -s "$BASE$a")" ;; esac
done <<< "$ALL"
# url(...) targets inside those stylesheets (fonts, images), relative to their sheet
for a in $(printf '%s\n' "$ALL" | grep -E '\.css'); do
  dir=${a%/*}; dir=${dir%%\?*}
  for u in $(curl -s "$BASE$a" | grep -o -E 'url\([^)]+\)' | sed -E "s/url\(['\"]?//; s/['\"]?\)//" | grep -v -E '^(data:|https?:|#)' | sort -u); do
    u=${u%%[?#]*}
    p=$(python3 -c 'import posixpath,sys; print(posixpath.normpath(posixpath.join(sys.argv[1], sys.argv[2])))' "$dir" "$u")
    expect 200 "$p"
  done
done
# the editor's dashboard, signed in as the admin
if [ -f .env ] && ADMIN_PW=$(grep -E '^OJS_ADMIN_PASSWORD=' .env | cut -d= -f2-) && [ -n "$ADMIN_PW" ]; then
  JAR="$WORK/jar"
  tok=$(curl -s -c "$JAR" "$BASE/index.php/$JOURNAL/login" | grep -o 'name="csrfToken"[^>]*value="[^"]*"' | sed -E 's/.*value="//; s/"$//')
  curl -s -b "$JAR" -c "$JAR" -o /dev/null --data-urlencode "username=admin" --data-urlencode "password=$ADMIN_PW" \
    --data-urlencode "csrfToken=$tok" "$BASE/index.php/$JOURNAL/login/signIn"
  DASH=$(curl -s -b "$JAR" "$BASE/index.php/$JOURNAL/dashboard/editorial")
  echo "-- editor dashboard ($(printf '%s' "$DASH" | wc -c) bytes)"
  for a in $(printf '%s' "$DASH" | assets | sort -u | grep '^/'); do expect 200 "$a"; done
fi
echo
[ "$fail" = 0 ] && echo "PASS" || { echo "FAILED"; exit 1; }
