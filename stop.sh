#!/bin/sh

# Stops platform and App containers without deleting generated runtime state.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
ENV_FILE="$ROOT/services/.env"
CORE_ENV_FILE="$ROOT/services/runtime/core/.env"
FOUNDATION_COMPOSE_FILE="$ROOT/services/compose/core/foundation/docker-compose.yaml"
ENTRY_COMPOSE_FILE="$ROOT/services/compose/entry/docker-compose.yaml"

[ "$#" -eq 0 ] || { echo 'this lifecycle entry takes no arguments' >&2; exit 2; }
[ -f "$ENV_FILE" ] || { echo 'deployment is not initialized' >&2; exit 1; }

for dependency in docker jq sha256sum; do
  command -v "$dependency" >/dev/null 2>&1 || { echo "$dependency is required" >&2; exit 1; }
done
. "$ROOT/scripts/native-runtime-stop.sh"
. "$ROOT/scripts/application-runtime-layout.sh"

deployment_lock_lifecycle "$ROOT"
docker compose version >/dev/null 2>&1 || { echo 'docker compose plugin is required' >&2; exit 1; }

compose() { docker compose "$@"; }

stop_compose_directory() {
  env_file=$1 directory=$2
  [ -f "$env_file" ] && [ -d "$directory" ] || return 0
  find "$directory" -name docker-compose.yaml -type f -print | sort -r | while IFS= read -r compose_file; do
    compose --env-file "$env_file" -f "$compose_file" stop
  done
}

stop_application_runtimes() {
  [ -d "$ROOT/apps/compose" ] || return 0
  application_runtime_compose_files "$ROOT" | while IFS= read -r compose_file; do
    runtime_root=$(application_runtime_root_for_compose "$ROOT" "$compose_file")
    application=$(basename "$(dirname "$compose_file")")
    if application_runtime_is_native "$ROOT" "$compose_file"; then continue; fi
    env_file="$runtime_root/.env"
    if [ -f "$env_file" ]; then
      compose --env-file "$env_file" -f "$compose_file" stop
    else
      compose -f "$compose_file" stop
    fi
  done
}

compose --env-file "$ENV_FILE" -f "$ENTRY_COMPOSE_FILE" stop
# Stop the executor before its workloads to prevent new deployments during stop.
PANEL_COMPOSE_FILE="$ROOT/services/runtime/core/compose/magicPanel/docker-compose.yaml"
if [ -f "$CORE_ENV_FILE" ] && [ -f "$PANEL_COMPOSE_FILE" ]; then
  compose --env-file "$CORE_ENV_FILE" -f "$PANEL_COMPOSE_FILE" stop
fi
stop_native_application_runtimes "$CORE_ENV_FILE" "$ROOT/services/runtime/native-resume.json"
stop_application_runtimes
stop_compose_directory "$CORE_ENV_FILE" "$ROOT/services/runtime/core/compose"
compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" stop
stop_compose_directory "$ENV_FILE" "$ROOT/services/compose/apm"
