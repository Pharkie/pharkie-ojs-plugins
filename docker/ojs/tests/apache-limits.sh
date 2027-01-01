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
OJS_JOURNAL_PATH=ea
OJS_JOURNAL_NAME="Test Journal"
OJS_JOURNAL_ACRONYM=TJ
OJS_JOURNAL_CONTACT_NAME="Test Contact"
OJS_JOURNAL_CONTACT_EMAIL=contact@test.invalid
OJS_PURCHASE_ARTICLE_FEE=3
OJS_PURCHASE_ISSUE_FEE=25
OJS_SUB_TYPES=Membership:50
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
[ "$got" = "421 1610612736 1879048192" ] && ok "ojs: cpu_shares, memory, memory+swap" || bad "ojs limits are '$got'"
got=$(docker exec "$OJS" cat /proc/sys/net/ipv4/tcp_abort_on_overflow)
[ "$got" = 1 ] && ok "a full queue resets connections" || bad "tcp_abort_on_overflow is '$got'"
got=$(docker exec "$OJS" cat /proc/sys/net/ipv4/tcp_syncookies)
[ "$got" = 0 ] && ok "no SYN cookies to let a burst past a full queue" || bad "tcp_syncookies is '$got'"
got=$(docker inspect -f '{{.HostConfig.CpuShares}}' "$DB")
[ "$got" = 421 ] && ok "ojs-db: cpu_shares" || bad "ojs-db cpu_shares is '$got'"
# The weight the kernel really uses (a container with no setting has 100).
weight=$(docker exec "$OJS" cat /sys/fs/cgroup/cpu.weight)
echo "cpu.weight=$weight, $(runc --version | head -1)"
[ "$weight" -le 50 ] && ok "at most half the CPU weight of an unset container" || bad "cpu.weight is $weight"
echo "PHP memory_limit: $(docker exec "$OJS" php -r 'echo ini_get("memory_limit");')"

echo "--- A journal with the sample issues"
docker exec "$OJS" mkdir -p /data
docker cp fixtures/sample-issues "$OJS:/data/sample-issues" >/dev/null
setup=$(docker exec "$OJS" bash /scripts/ojs/setup-ojs.sh --with-sample-data 2>&1) ||
  { tail -20 <<<"$setup"; echo "Journal setup failed." >&2; exit 1; }
# shellcheck disable=SC2016
docker exec "$OJS" sh -c 'echo "<?php sleep((int)(\$_GET[\"s\"] ?? 0)); echo 1;" > /var/www/html/zz_limits_test.php'

# load PATH|FILE-OF-PATHS CONCURRENCY TOTAL: a summary by status of the seconds
# each request took. With a file, the requests go round its paths.
load() {
  python3 - "http://127.0.0.1:$PORT" "$1" "$2" "$3" <<'PY'
import collections, concurrent.futures, os, sys, time, urllib.error, urllib.request
base, what, concurrency, total = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
paths = open(what).read().split() if os.path.isfile(what) else [what]
class Stay(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None
opener = urllib.request.build_opener(Stay)
def get(n):
    start = time.monotonic()
    try:
        req = urllib.request.Request(base + paths[n % len(paths)], headers={"Host": "localhost"})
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

# Real reader pages from the imported issues: every article page, the issue
# pages, the archive, search and the article PDFs, keeping those that answer 200.
base="http://127.0.0.1:$PORT"
page() { curl -s -H 'Host: localhost' "$base$1"; }
PAGES=$(mktemp)
{
  echo /index.php/ea/issue/archive
  echo /index.php/ea/search/search?query=therapy
  issues=$(page /index.php/ea/issue/archive | grep -oE '/ea/issue/view/[0-9]+' | sort -u)
  for i in $issues; do
    echo "/index.php$i"
    page "/index.php$i" | grep -oE '/ea/article/(view|download)/[0-9]+(/[0-9]+)?' | sort -u | sed 's#^#/index.php#'
  done
} > "$PAGES.all"
while read -r p; do
  code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: localhost' "$base$p")
  [ "$code" = 200 ] && echo "$p"
done < "$PAGES.all" > "$PAGES"
echo "Pages that answer 200: $(wc -l < "$PAGES") of $(wc -l < "$PAGES.all")"
[ "$(grep -c '/article/view/' "$PAGES")" -ge 10 ] || { echo "Too few article pages to measure with." >&2; exit 1; }

echo "--- Real pages, quiet (1 at a time)"
load "$PAGES" 1 20

# Memory of each Apache process as the kernel shares it out (PSS: a shared page
# is divided among those sharing it), sampled until the stop file appears.
cat > "$PAGES.pss.py" <<'PY'
import json, os, subprocess, sys, time
container, stop, out = sys.argv[1:]
best = {"processes": 0, "max_worker_pss": 0, "max_total_pss": 0, "max_total_rss": 0, "max_total_swap": 0,
        "max_cgroup_anon": 0, "max_cgroup_current": 0, "total_pss_per_process": 0}
cid = subprocess.check_output(["docker", "inspect", "-f", "{{.Id}}", container], text=True).strip()
group = f"/sys/fs/cgroup/system.slice/docker-{cid}.scope"
while not os.path.exists(stop):
    top = subprocess.run(["docker", "top", container, "-eo", "pid,comm"], capture_output=True, text=True).stdout
    procs = []
    for line in top.splitlines()[1:]:
        pid, comm = line.split(None, 1)
        if comm.strip() != "apache2":
            continue
        try:
            with open(f"/proc/{pid}/smaps_rollup") as f:
                procs.append({l.split(":")[0]: int(l.split()[1]) // 1024 for l in f if l.endswith("kB\n")})
        except OSError:
            pass
    if procs:
        total = sum(p["Pss"] for p in procs)
        best["processes"] = max(best["processes"], len(procs))
        best["max_worker_pss"] = max(best["max_worker_pss"], max(p["Pss"] for p in procs))
        if total > best["max_total_pss"]:
            best["max_total_pss"] = total
            best["total_pss_per_process"] = total // len(procs)
        best["max_total_rss"] = max(best["max_total_rss"], sum(p["Rss"] for p in procs))
        best["max_total_swap"] = max(best["max_total_swap"], sum(p.get("SwapPss", 0) for p in procs))
    with open(group + "/memory.current") as f:
        best["max_cgroup_current"] = max(best["max_cgroup_current"], int(f.read()) >> 20)
    with open(group + "/memory.stat") as f:
        anon = next(int(l.split()[1]) for l in f if l.startswith("anon "))
    best["max_cgroup_anon"] = max(best["max_cgroup_anon"], anon >> 20)
    time.sleep(0.5)
with open(out, "w") as f:
    json.dump(best, f)
PY

echo "--- Memory: 48 at a time, 2000 requests, every worker busy"
sudo python3 -I "$PAGES.pss.py" "$OJS" "$PAGES.stop" "$PAGES.json" & S=$!
out=$(load "$PAGES" 48 2000); echo "$out"
touch "$PAGES.stop"; wait "$S"
echo "Memory, MB: $(cat "$PAGES.json")"
MEM_PSS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["max_total_pss"])' "$PAGES.json") || MEM_PSS=99999
# Room is left beside Apache for a command-line job and the kernel's own use.
[ "$MEM_PSS" -le 1228 ] && ok "Apache at its busiest is under 80% of the limit: ${MEM_PSS} MB" || bad "Apache used ${MEM_PSS} MB of 1536"

PEAK=$(mktemp)
echo "--- Real pages, 100 at a time, 600 requests"
watch_peak "$PEAK" & W=$!
out=$(load "$PAGES" 100 600); echo "$out"
kill "$W" 2>/dev/null; wait "$W" 2>/dev/null
echo "Apache processes at peak: $(cat "$PEAK")"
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
# Nobody gets past a full queue: what is served is what the 24 workers and the
# 48-place queue (Linux holds one more) take at the start, 73, and a few that
# slip in as workers start. Over 80 means connections were held back and let in
# later (tcp_syncookies in docker-compose.yml).
count=$(echo "$out" | sed -nE 's/^200 count=([0-9]+) .*/\1/p')
[ "${count:-999}" -le 80 ] && ok "only the workers and the queue are served: $count" || bad "${count:-?} requests got past a full queue"
# Nobody is left hanging: the slowest served request waited its turn in that
# queue (three rounds of 8 s and then its own), and none timed out.
served=$(echo "$out" | sed -nE 's/^200 .* max=([0-9]+)\..*/\1/p')
[ "${served:-999}" -le 35 ] && ! grep -q '^0 ' <<<"$out" && ok "no request hung" || bad "a request waited ${served:-?}s or never got an answer"

echo "--- After the flood"
sleep 5
out=$(load /index.php/ea/issue/archive 1 3); echo "$out"
grep -q '^200 count=3 ' <<<"$out" && ok "serves normally again" || bad "did not recover"
kills=$(docker exec "$OJS" sed -n 's/^oom_kill //p' /sys/fs/cgroup/memory.events)
[ "$kills" = 0 ] && ok "no process killed for memory" || bad "oom_kill=$kills"
rm -f "$PEAK" "$PAGES" "$PAGES".*
exit $fail
