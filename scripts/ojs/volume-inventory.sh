#!/bin/bash
# What the next OJS image's code sync will do to the files already in the
# ojs_data volume (/var/www/html). Read-only. Run on the server, in the project
# directory, before an upgrade (docs/ojs-upgrade.md).
#
#   scripts/ojs/volume-inventory.sh
#
# It compares the volume with the image the ojs container runs now, which is
# the code the volume should hold. The sync itself works from the new image,
# so a file the new release adds or drops is the release's business and is
# not listed:
#
#   replaced  a file that differs from that image: a hand edit. The sync puts
#             the new image's copy in its place (a patch in docker/ojs/patches/
#             is how a core change survives an upgrade).
#   deleted   a file the image does not have, inside a directory the image
#             ships. The sync removes it.
#   kept      a top-level entry or a plugin folder the image does not ship,
#             such as a site verification file or a plugin installed by hand.
#             The sync leaves it alone.
#
# cache/, public/ and config.inc.php are never touched and are not listed.
set -eo pipefail

cd "$(dirname "$0")/../.."
DC="docker compose -f docker-compose.yml -f docker-compose.staging.yml"
CID=$($DC ps -aq ojs)
[ -n "$CID" ] || { echo "No ojs container in this project." >&2; exit 1; }
# The image the container runs, by ID: after a build the name points at the new one.
IMG=$(docker inspect --format '{{.Image}}' "$CID")
VOL=$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/var/www/html"}}{{.Name}}{{end}}{{end}}' "$CID")
[ -n "$VOL" ] || { echo "The ojs container has no volume at /var/www/html." >&2; exit 1; }
echo "Volume $VOL against the image the ojs container runs ($(docker inspect --format '{{.Config.Image}}' "$CID"), ${IMG:7:12})"

docker run --rm --entrypoint bash -v "$VOL":/live:ro "$IMG" -c '
  set -o pipefail
  cd /var/www/html
  find . -path ./cache -prune -o -path ./public -prune -o -type f ! -name config.inc.php -print0 \
    | xargs -0 sha256sum > /tmp/sums
  cd /live
  sha256sum -c --quiet /tmp/sums 2>/dev/null | sed -n "s/^\.\/\(.*\): FAILED.*/replaced  \1/p"
  find . -path ./cache -prune -o -path ./public -prune -o -type f ! -name config.inc.php ! -name .ojs-code-id -print \
    | sed "s:^\./::" | while IFS= read -r f; do
      [ -e "/var/www/html/$f" ] && continue
      top=${f%%/*}
      if [ ! -e "/var/www/html/$top" ]; then echo "kept      $top"; continue; fi
      if [ "$top" = plugins ]; then
        cat=$(echo "$f" | cut -d/ -f2); name=$(echo "$f" | cut -d/ -f3)
        if [ ! -e "/var/www/html/plugins/$cat" ]; then echo "kept      plugins/$cat"; continue; fi
        if [ -n "$name" ] && [ ! -e "/var/www/html/plugins/$cat/$name" ]; then
          echo "kept      plugins/$cat/$name"; continue
        fi
      fi
      echo "deleted   $f"
    done | sort -u
' 2>&1 | grep -v 'requested image.s platform'
