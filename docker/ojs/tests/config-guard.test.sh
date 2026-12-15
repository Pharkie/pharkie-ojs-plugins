#!/bin/bash
# Tests that the rendered OJS config opens with PKP's exit guard, and that the
# entrypoint's check refuses a render without it. Renders the template the way
# entrypoint.sh does (envsubst, same variable list) and runs the entrypoint's
# own check against it.
#
#   docker/ojs/tests/config-guard.test.sh
set -uo pipefail
HERE=$(cd "$(dirname "$0")/.." && pwd)
GUARD='; <?php exit; // DO NOT DELETE?>'
fail=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1"; fail=1; }

# 1. the template opens with the guard, as PKP's own template does
[ "$(head -n 1 "$HERE/config.inc.php.tmpl")" = "$GUARD" ] && ok "template line 1 is the guard" || bad "template line 1 is not the guard"

# 2. envsubst over the entrypoint's variable list leaves it intact
VARS=$(sed -n "s/^VARS=\\(.*\\)\$/\\1/p; s/^VARS=\"\\\$VARS \"\\(.*\\)\$/\\1/p" "$HERE/entrypoint.sh" | tr -d "'" | tr '\n' ' ')
RENDERED=$(mktemp)
trap 'rm -f "$RENDERED"' EXIT
if command -v envsubst >/dev/null; then
  OJS_APP_KEY=k OJS_BASE_URL=http://x envsubst "$VARS" < "$HERE/config.inc.php.tmpl" > "$RENDERED"
  [ "$(head -n 1 "$RENDERED")" = "$GUARD" ] && ok "rendered config line 1 is the guard" || bad "rendered config line 1 is not the guard"
else
  echo "skip envsubst not installed here (the stack test covers the render)"
  cp "$HERE/config.inc.php.tmpl" "$RENDERED"
fi

# 3. the entrypoint's check, taken from entrypoint.sh itself
CHECK=$(awk '/^if \[ "\$\(head -n 1 "\$CONFIG"\)"/,/^fi$/' "$HERE/entrypoint.sh")
[ -n "$CHECK" ] || bad "no guard check in entrypoint.sh"
run_check() { ( CONFIG=$1; eval "$CHECK" ) 2>&1; }
run_check "$RENDERED" >/dev/null && ok "check passes a guarded config" || bad "check refused a guarded config"
printf 'installed = On\n' > "$RENDERED"
out=$(run_check "$RENDERED"); rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q 'not PKP.s guard' && ok "check refuses an unguarded config (exit $rc)" || bad "check let an unguarded config through"
printf ';\n%s\n' "$GUARD" > "$RENDERED"
run_check "$RENDERED" >/dev/null && bad "check let a guard on line 2 through" || ok "check refuses the guard on line 2"

[ "$fail" = 0 ] && echo PASS || { echo FAILED; exit 1; }
