#!/bin/sh

# Loads every image archive included in an offline release package.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
. "$ROOT/scripts/deployment-mode.sh"
IMAGE_ROOT="$ROOT/images"

command -v docker >/dev/null 2>&1 || { echo 'docker is required' >&2; exit 1; }
[ -d "$IMAGE_ROOT" ] || { echo 'offline image directory is unavailable' >&2; exit 1; }

LOCK_FILE="$ROOT/services/images.lock.json"
[ -f "$LOCK_FILE" ] || { echo 'offline image lock is unavailable' >&2; exit 1; }

if ! find "$IMAGE_ROOT" -maxdepth 1 -name '*.tar' -type f -print -quit | grep -q .; then
  echo 'no offline image archive was found' >&2
  exit 1
fi

deployment_lock_lifecycle "$ROOT"
find "$IMAGE_ROOT" -maxdepth 1 -name '*.tar' -type f -print | sort | while IFS= read -r archive; do
  docker load -i "$archive"
done

deployment_validate_image_lock "$ROOT" "$LOCK_FILE"
