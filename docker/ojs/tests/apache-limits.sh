#!/bin/bash
# Checks the journal's flood limits against the real image: a throwaway stack
# (its own compose project, database and made-up passwords) behind a plain
# Caddy, then a small flood. Run in CI (.github/workflows/journal-limits.yml)
# or on a machine with Docker and NO journal stack up. Never point it at a
# server: it starts everything it talks to.
#
#   docker/ojs/tests/apache-limits.sh
set -uo pipefail
cd "$(dirname "$0")/../../.." || exit 2

PROJECT=ojs-limits
PORT=18088
CADDY=ojs-limits-caddy
ENV_FILE=$(mktemp)
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

if [ -n "$(docker ps -q --filter label=com.docker.compose.service=ojs)" ]; then
  echo "A journal stack is already running here; stop it first." >&2
  exit 2
fi

# Every variable the compose files name gets a placeholder; the ones the
# journal uses get working throwaway values.
PASS=$(head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n')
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
OJS_BASE_URL=http://localhost
OJS_TIMEZONE=Europe/London
OJS_API_KEY_SECRET=$PASS
OJS_SMTP_ENABLED=Off
VARS
} > "$ENV_FILE"
dc() { docker compose -p "$PROJECT" --env-file "$ENV_FILE" -f docker-compose.yml -f docker-compose.staging.yml "$@"; }

MADE_NET=""
docker network inspect sea-net >/dev/null 2>&1 || { docker network create sea-net >/dev/null && MADE_NET=1; }
cleanup() {
  docker rm -f "$CADDY" >/dev/null 2>&1
  dc down -v >/dev/null 2>&1
  [ -n "$MADE_NET" ] && docker network rm sea-net >/dev/null 2>&1
  rm -f "$ENV_FILE"
}
trap cleanup EXIT

dc up -d --build ojs ojs-db || { echo "The stack did not start." >&2; exit 1; }
OJS=$(dc ps -q ojs)
DB=$(dc ps -q ojs-db)
echo "Waiting for OJS to install..."
for _ in $(seq 1 90); do
  logs=$(docker logs "$OJS" 2>&1)
  [[ $logs == *"OJS install complete"* ]] && break
  sleep 5
done
[[ $logs == *"OJS install complete"* ]] || { tail -30 <<<"$logs"; echo "OJS did not install." >&2; exit 1; }
docker run -d --name "$CADDY" --network sea-net -p "127.0.0.1:$PORT:80" caddy:2 \
  caddy reverse-proxy --from :80 --to ojs:80 >/dev/null || exit 1
sleep 3

echo "--- Config"
[[ $(docker exec "$OJS" apache2ctl -t 2>&1) == *"Syntax OK"* ]] && ok "apache2ctl -t" || bad "apache2ctl -t"
[[ $(docker exec "$OJS" apache2ctl -M 2>/dev/null) == *mpm_prefork* ]] && ok "prefork is the MPM in use" || bad "not prefork: the worker settings do nothing"
got=$(docker inspect -f '{{.HostConfig.CpuShares}} {{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}' "$OJS")
[ "$got" = "512 1610612736 3221225472" ] && ok "ojs: cpu_shares, memory, memory+swap" || bad "ojs limits are '$got'"
got=$(docker exec "$OJS" cat /proc/sys/net/ipv4/tcp_abort_on_overflow)
[ "$got" = 1 ] && ok "a full queue resets connections" || bad "tcp_abort_on_overflow is '$got'"
got=$(docker inspect -f '{{.HostConfig.CpuShares}}' "$DB")
[ "$got" = 512 ] && ok "ojs-db: cpu_shares" || bad "ojs-db cpu_shares is '$got'"
# shellcheck disable=SC2016
docker exec "$OJS" sh -c 'echo "<?php sleep((int)(\$_GET[\"s\"] ?? 0)); echo 1;" > /var/www/html/zz_limits_test.php'

# load PATH CONCURRENCY TOTAL: each request's status and seconds, then a summary.
load() {
  python3 - "http://127.0.0.1:$PORT$1" "$2" "$3" <<'PY'
import collections, concurrent.futures, sys, time, urllib.error, urllib.request
url, concurrency, total = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
class Stay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None
opener = urllib.request.build_opener(Stay)
def get(_):
    start = time.monotonic()
    try:
        req = urllib.request.Request(url, headers={"Host": "localhost"})
        with opener.open(req, timeout=90) as r:
            r.read()
            code = r.status
    except urllib.error.HTTPError as e:
        code = e.code
    except Exception:
        code = 0
    return code, time.monotonic() - start
with concurrent.futures.ThreadPoolExecutor(concurrency) as pool:
    results = list(pool.map(get, range(total)))
by = collections.defaultdict(list)
for code, secs in results:
    by[code].append(secs)
for code in sorted(by):
    s = sorted(by[code])
    print(f"{code} count={len(s)} median={s[len(s)//2]:.2f} max={s[-1]:.2f}")
PY
}
# Apache processes in the container (the parent and its children).
apaches() { docker exec "$OJS" sh -c 'n=0; for f in /proc/[0-9]*/comm; do [ "$(cat $f 2>/dev/null)" = apache2 ] && n=$((n+1)); done; echo $n'; }
watch_peak() {  # OUTFILE: until killed, the most Apache processes seen
  local peak=0 n
  while :; do
    n=$(apaches); [ "${n:-0}" -gt "$peak" ] && peak=$n && echo "$peak" > "$1"
    sleep 0.5
  done
}
PEAK=$(mktemp)

# The first of OJS's own pages that renders (a redirect is followed by nobody
# here). This is a bare install with no journal, lighter than a real article.
PAGE=""
for p in /index.php/index/en/login /index.php/index/login /index.php/index/en /index.php/index /index/en/login; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: localhost' "http://127.0.0.1:$PORT$p")
  echo "$p -> $code"
  [ "$code" = 200 ] && { PAGE=$p; break; }
done
[ -n "$PAGE" ] || { echo "No OJS page answered 200." >&2; exit 1; }

echo "--- Real pages, quiet (1 at a time)"
load "$PAGE" 1 5

echo "--- Real pages, 100 at a time, 600 requests"
watch_peak "$PEAK" & W=$!
out=$(load "$PAGE" 100 600); echo "$out"
kill "$W" 2>/dev/null; wait "$W" 2>/dev/null
echo "Apache processes at peak: $(cat "$PEAK")"
echo "Memory peak, bytes: ojs $(docker exec "$OJS" cat /sys/fs/cgroup/memory.peak), ojs-db $(docker exec "$DB" cat /sys/fs/cgroup/memory.peak)"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' "$OJS" "$DB"
[ "$(cat "$PEAK")" -le 25 ] && ok "no more than 24 workers" || bad "more than 24 workers"
grep -q '^200 ' <<<"$out" && ok "pages are served during the flood" || bad "no page was served during the flood"

echo "--- Full queue: 250 requests at once, each holding a worker for 8 s"
: > "$PEAK"
watch_peak "$PEAK" & W=$!
out=$(load "/zz_limits_test.php?s=8" 250 250); echo "$out"
kill "$W" 2>/dev/null; wait "$W" 2>/dev/null
echo "Apache processes at peak: $(cat "$PEAK")"
[ "$(cat "$PEAK")" = 25 ] && ok "exactly 24 workers plus the parent" || bad "expected 25 processes"
refused=$(echo "$out" | sed -nE 's/^502 count=([0-9]+) .*/\1/p')
slowest=$(echo "$out" | sed -nE 's/^502 .* max=([0-9]+)\..*/\1/p')
[ "${refused:-0}" -ge 100 ] && ok "past the queue, requests are refused (502): $refused" || bad "expected most requests refused, got ${refused:-0}"
[ "${slowest:-99}" -le 6 ] && ok "refused within seconds" || bad "a refusal took ${slowest:-?}s"
# Nobody is left hanging: the slowest served request waited its turn behind at
# most two rounds of 8 s, and none timed out.
served=$(echo "$out" | sed -nE 's/^200 .* max=([0-9]+)\..*/\1/p')
[ "${served:-999}" -le 35 ] && ! grep -q '^0 ' <<<"$out" && ok "no request hung" || bad "a request waited ${served:-?}s or never got an answer"

echo "--- After the flood"
sleep 5
out=$(load "$PAGE" 1 3); echo "$out"
grep -q '^200 count=3 ' <<<"$out" && ok "serves normally again" || bad "did not recover"
kills=$(docker exec "$OJS" sed -n 's/^oom_kill //p' /sys/fs/cgroup/memory.events)
[ "$kills" = 0 ] && ok "no process killed for memory" || bad "oom_kill=$kills"
rm -f "$PEAK"
exit $fail
