#!/bin/bash
# Exercise environment generation in an isolated directory with synthetic templates.
#   scripts/infra/tests/generate-env.test.sh
set -euo pipefail

HERE=$(cd "$(dirname "$0")/.." && pwd)
umask 077
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/scripts/infra"
cp "$HERE/generate-env.sh" "$WORK/scripts/infra/"
GENERATOR="$WORK/scripts/infra/generate-env.sh"
EXISTING_VALUE=$(openssl rand -hex 8)
QUOTED_VALUE="\"$EXISTING_VALUE # value\""

cat > "$WORK/.env.example" <<EOF
DB_PASSWORD=
WP_DB_PASSWORD=   # matched password
WP_ADMIN_PASSWORD=$EXISTING_VALUE
OJS_ADMIN_PASSWORD=$QUOTED_VALUE
OJS_DB_PASSWORD=# without preceding whitespace
WPOJS_API_KEY=
WPOJS_API_KEY_SECRET=
TEMPLATE_MARKER=example
EOF
printf 'AUTH_KEY=\t\n' >> "$WORK/.env.example"

check() {
  local description="$1"
  shift
  if ! "$@"; then
    echo "FAIL $description"
    exit 1
  fi
  echo "ok   $description"
}

"$GENERATOR" "$WORK/.env" >/dev/null
check 'plain blank value filled' grep -qE '^DB_PASSWORD=[A-Za-z0-9+/]+={0,2}$' "$WORK/.env"
check 'comment preserved' grep -qE '^WP_DB_PASSWORD=[A-Za-z0-9+/]+={0,2} # matched password$' "$WORK/.env"
check 'comment without preceding whitespace preserved' grep -qE '^OJS_DB_PASSWORD=[A-Za-z0-9+/]+={0,2} # without preceding whitespace$' "$WORK/.env"
check 'whitespace-only value filled' grep -qE '^AUTH_KEY=[A-Za-z0-9+/]+={0,2}$' "$WORK/.env"
check 'existing value retained' grep -Fqx "WP_ADMIN_PASSWORD=$EXISTING_VALUE" "$WORK/.env"
check 'existing quoted value retained' grep -Fqx "OJS_ADMIN_PASSWORD=$QUOTED_VALUE" "$WORK/.env"
check 'example template selected' grep -qx 'TEMPLATE_MARKER=example' "$WORK/.env"
check 'generated API key filled' grep -qE '^WPOJS_API_KEY=[a-f0-9]{64}$' "$WORK/.env"
check 'generated database passwords match' test "$(sed -n 's/^DB_PASSWORD=//p' "$WORK/.env")" = "$(sed -n 's/^WP_DB_PASSWORD=\([^ ]*\).*/\1/p' "$WORK/.env")"
check 'generated API keys match' test "$(sed -n 's/^WPOJS_API_KEY=//p' "$WORK/.env")" = "$(sed -n 's/^WPOJS_API_KEY_SECRET=//p' "$WORK/.env")"

cp "$WORK/.env" "$WORK/original"
if "$GENERATOR" "$WORK/.env" >/dev/null; then
  echo 'FAIL existing output was accepted'
  exit 1
fi
check 'existing output untouched' cmp -s "$WORK/.env" "$WORK/original"

printf 'TEMPLATE_MARKER=dev\nDB_PASSWORD=%s\n' "$EXISTING_VALUE" > "$WORK/.env.dev"
"$GENERATOR" "$WORK/dev.env" >/dev/null
check 'dev template preferred' grep -qx 'TEMPLATE_MARKER=dev' "$WORK/dev.env"
check 'dev template value retained' grep -Fqx "DB_PASSWORD=$EXISTING_VALUE" "$WORK/dev.env"

echo PASS
