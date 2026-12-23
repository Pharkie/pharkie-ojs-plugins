#!/bin/bash
# Exercise the journal vhost against fixture responses, without OJS or its database.
# Run docker/caddy/tests/ojs-session-cookie.test.sh with Docker running.
set -euo pipefail
cd "$(dirname "$0")/../../.."

work=$(mktemp -d)
container=''
cleanup() {
  if [ -n "$container" ]; then
    docker rm -f "$container" >/dev/null 2>&1 || true
  fi
  rm -rf "$work"
}
trap cleanup EXIT

cat >"$work/Caddyfile" <<'CADDY'
{
	admin off
	auto_https disable_redirects
	order respond first
}

(cloudflare_origin_only) {
}

(journal_sync_api_lock) {
}

http://:8088 {
	bind 127.0.0.1
	handle /session {
		header {
			+Set-Cookie "OJSSID=fixture; Path=/; HttpOnly; SameSite=Lax"
			+Set-Cookie "OJSSID_other=keep; Path=/; SameSite=Lax"
			+Set-Cookie "preferences=keep; Path=/; HttpOnly"
			X-Fixture keep
		}
		redir * /done 302
	}
	handle /done {
		route {
			header {
				+Set-Cookie "OJSSID=; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=0"
				+Set-Cookie "OJSSID=existing; Path=/different; sEcUrE; HttpOnly"
			}
			respond 204
		}
	}
	handle {
		respond 204
	}
}
CADDY

# Use a local certificate, fixture upstream and a disposable log location.
python3 - >>"$work/Caddyfile" <<'PY'
import re
from pathlib import Path

vhost = Path("docker/caddy/conf.d/ojs.caddy").read_text()
vhost, count = re.subn(r"\n\ttls \{.*?\n\t\}", "\n\ttls internal", vhost, count=1, flags=re.S)
assert count == 1, "Journal TLS block not found"
print(vhost.replace("ojs:80", "127.0.0.1:8088").replace("/var/log/caddy/", "/tmp/"))
PY

container=$(docker run -d -p 127.0.0.1::8443 \
  -e CADDY_OJS_DOMAIN=https://localhost:8443 \
  -v "$work/Caddyfile:/etc/caddy/Caddyfile:ro" caddy:2.11.9-alpine)
port=$(docker port "$container" 8443/tcp)
base="https://localhost:${port##*:}"
for _ in $(seq 1 15); do
  if docker cp "$container:/data/caddy/pki/authorities/local/root.crt" "$work/root.crt" 2>/dev/null; then
    break
  fi
  sleep 1
done
if [ ! -s "$work/root.crt" ]; then
  docker logs "$container" >&2
  exit 1
fi

check_response() {
  local path=$1 status=$2 actual_status
  if ! actual_status=$(curl --silent --show-error --noproxy '*' --cacert "$work/root.crt" \
    --retry 10 --retry-all-errors --retry-delay 1 --max-time 5 \
    --dump-header "$work/headers" --output /dev/null --write-out '%{http_code}' "$base$path"); then
    docker logs "$container" >&2
    exit 1
  fi
  if [ "$actual_status" != "$status" ]; then
    echo "$path: expected HTTP $status, got $actual_status" >&2
    cat "$work/headers" >&2
    exit 1
  fi
  # Compare all cookie lines independently, including order and attribute text.
  awk 'tolower($0) ~ /^set-cookie:/ { sub(/\r$/, ""); sub(/^[^:]+: /, ""); print }' \
    "$work/headers" >"$work/cookies"
  diff -u - "$work/cookies"
}

check_response /session 302 <<'COOKIES'
OJSSID=fixture; Path=/; HttpOnly; SameSite=Lax; Secure
OJSSID_other=keep; Path=/; SameSite=Lax
preferences=keep; Path=/; HttpOnly
COOKIES
grep -iq $'^X-Fixture: keep\r$' "$work/headers"
grep -iq $'^Location: /done\r$' "$work/headers"

check_response /done 204 <<'COOKIES'
OJSSID=; Path=/; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=0; Secure
OJSSID=existing; Path=/different; sEcUrE; HttpOnly
COOKIES

check_response /without-cookie 204 </dev/null
echo 'Journal session cookie checks passed.'
