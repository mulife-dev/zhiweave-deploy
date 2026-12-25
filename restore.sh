#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
command -v python3 >/dev/null 2>&1 || { echo 'python3 is required' >&2; exit 1; }
deployment_lock_lifecycle "$ROOT"
exec python3 "$ROOT/scripts/platform-snapshot.py" restore --root "$ROOT" "$@"
