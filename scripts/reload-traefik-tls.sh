#!/bin/sh

# acme.sh persists this exact command for renewals. Restarting the fixed entry
# container guarantees Traefik opens the newly installed key and full chain;
# a file mtime change alone may be discarded as unchanged dynamic config.
set -eu

command -v docker >/dev/null 2>&1 || { echo 'docker is required to reload Traefik TLS' >&2; exit 1; }
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
deployment_lock_lifecycle "$ROOT"
running=$(docker inspect --format '{{.State.Running}}' traefik 2>/dev/null) || exit 0
# Initialization may not have created ingress yet; a deliberate platform stop
# also remains stopped. The next ordinary start opens the renewed files.
[ "$running" = true ] || exit 0
docker restart traefik >/dev/null
