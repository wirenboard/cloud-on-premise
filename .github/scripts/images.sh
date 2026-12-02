#!/usr/bin/env bash
# Usage: images.sh [IMAGE...]  (every image of docker-compose.yml, plus the given ones)
set -uo pipefail

inspect() { skopeo inspect --no-creds --retry-times 3 --override-os linux --override-arch amd64 "$@"; }
failed=0

version="$(tr -d '[:space:]' < VERSION)"
images="$(sed -nE 's#^ +image: *([^ ]+).*#\1#p' docker-compose.yml | sed "s/\${VERSION}/$version/" | sort -u)"
for image in $images "$@"; do
    if out="$(inspect --raw "docker://$image" 2>&1)"; then
        echo "ok   $image"
    else
        echo "FAIL $image: ${out##*$'\n'}"; failed=1
    fi
done
exit "$failed"
