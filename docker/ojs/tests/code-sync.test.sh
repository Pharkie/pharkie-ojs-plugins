#!/bin/bash
# Tests the code sync in docker/ojs/entrypoint.sh: what reaches the ojs_data
# volume from a new image, and what is left alone. Runs the entrypoint's own
# functions, with the image's rsync, on throwaway directories.
#
#   docker/ojs/tests/code-sync.test.sh               # uses pharkie-ojs-plugins-ojs
#   OJS_IMAGE=<image> docker/ojs/tests/code-sync.test.sh
#
# Needs an image built from docker/ojs/Dockerfile (it brings rsync):
# `docker compose build ojs`. Touches nothing outside its own container.
set -uo pipefail

if [ "${1:-}" != "--in-container" ]; then
  HERE=$(cd "$(dirname "$0")/.." && pwd)
  IMAGE=${OJS_IMAGE:-pharkie-ojs-plugins-ojs}
  docker image inspect "$IMAGE" >/dev/null 2>&1 \
    || { echo "No image $IMAGE: build it (docker compose build ojs) or set OJS_IMAGE." >&2; exit 2; }
  exec docker run --rm --entrypoint bash -v "$HERE":/ojs:ro "$IMAGE" /ojs/tests/code-sync.test.sh --in-container
fi

# shellcheck source=/dev/null  # the functions between the markers in entrypoint.sh
source <(sed -n '/^# BEGIN code sync functions/,/^# END code sync functions/p' /ojs/entrypoint.sh)
type code_sync >/dev/null 2>&1 || { echo "FAIL: no code sync functions in entrypoint.sh"; exit 1; }

SRC=$(mktemp -d) DEST=$(mktemp -d) LOG=$(mktemp)
put() { mkdir -p "$(dirname "$1")" && printf '%s' "$2" > "$1"; }

# The new image's code. Each new file differs from the old in size: rsync
# skips a file whose size and time both match, and these are all written in
# the same second.
put "$SRC/index.php" "new code"
put "$SRC/lib/pkp/core.php" "new code"
put "$SRC/plugins/generic/shipped/version.xml" "new code"
put "$SRC/config.TEMPLATE.inc.php" "new code"

# The volume as an older image and the server left it
put "$DEST/index.php" old
put "$DEST/lib/pkp/core.php" "edited by hand"
put "$DEST/lib/pkp/stray.php" stray
put "$DEST/lib/pkp/stray[1].php" stray
put "$DEST/plugins/generic/shipped/version.xml" old
put "$DEST/plugins/generic/shipped/leftover.php" stray
put "$DEST/config.inc.php" config
put "$DEST/cache/compiled.php" cache
put "$DEST/public/site/logo.png" logo
put "$DEST/probe-verification.html" kept
put "$DEST/verify[1].html" kept
put "$DEST/google*.html" kept
put "$DEST/inde?.php" kept
put "$DEST/back\\slash.txt" kept
put "$DEST/both\\[x].txt" kept
put "$DEST/plugins/generic/byhand/version.xml" kept
put "$DEST/plugins/generic/by[hand]/version.xml" kept
put "$DEST/plugins/custom/tool/version.xml" kept
ln -s /nowhere "$DEST/dangling-link"

pass=0 fail=0
is() {  # PATH EXPECTED
  local got
  got=$(cat "$DEST/$1" 2>/dev/null || echo "(missing)")
  if [ "$got" = "$2" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1 is '$got', expected '$2'"; fi
}
gone() {  # PATH
  if [ -e "$DEST/$1" ]; then fail=$((fail + 1)); echo "FAIL: $1 should have been deleted"; else pass=$((pass + 1)); fi
}

code_sync "$SRC" "$DEST" "$LOG" || { echo "FAIL: rsync failed"; cat "$LOG"; exit 1; }

# The image's code arrives, hand edits included
is index.php "new code"
is lib/pkp/core.php "new code"
is plugins/generic/shipped/version.xml "new code"
is config.TEMPLATE.inc.php "new code"
# Files the image does not ship, inside folders it does, go
gone lib/pkp/stray.php
gone "lib/pkp/stray[1].php"
gone plugins/generic/shipped/leftover.php
# Never touched
is config.inc.php config
is cache/compiled.php cache
is public/site/logo.png logo
# Top-level entries and plugins the image does not ship stay, whatever their names
is probe-verification.html kept
is "verify[1].html" kept
is "google*.html" kept
is "inde?.php" kept
is "back\\slash.txt" kept
is "both\\[x].txt" kept
is plugins/generic/byhand/version.xml kept
is "plugins/generic/by[hand]/version.xml" kept
is plugins/custom/tool/version.xml kept
if [ -L "$DEST/dangling-link" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: dangling-link (a symlink to nothing) should have been kept"; fi

echo "code sync: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
