#!/bin/sh

# Stops and removes every deployment-owned container and removes the configured
# deployment network. Generated data, secrets, and runtime state remain intact
# unless --purge is explicitly passed; static and immutable inputs are preserved.
set -eu

if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && [ "${MAGIC_DEPLOYMENT_USER_HANDOFF:-}" != 1 ]; then
  exec sudo -E -H -u "$SUDO_USER" env MAGIC_DEPLOYMENT_USER_HANDOFF=1 "$0" "$@"
fi

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
. "$ROOT/scripts/deployment-mode.sh"
. "$ROOT/scripts/native-runtime-stop.sh"
. "$ROOT/scripts/application-runtime-layout.sh"

PURGE_DATA=false

usage() {
  cat <<EOF
Usage: $0 [--purge]

  --purge  Also remove deployment-generated runtime state, data, logs, temp
           directories, secrets, and environment files after container teardown.
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --purge)
      PURGE_DATA=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

for dependency in docker jq sha256sum; do
  command -v "$dependency" >/dev/null 2>&1 || { echo "$dependency is required" >&2; exit 1; }
done

ENV_FILE="$ROOT/services/.env"
CORE_ENV_FILE="$ROOT/services/runtime/core/.env"
FOUNDATION_COMPOSE_FILE="$ROOT/services/compose/core/foundation/docker-compose.yaml"
ENTRY_COMPOSE_FILE="$ROOT/services/compose/entry/docker-compose.yaml"
APM_COMPOSE_FILE="$ROOT/services/compose/apm/docker-compose.yaml"
PANEL_COMPOSE_FILE="$ROOT/services/runtime/core/compose/magicPanel/docker-compose.yaml"

[ -f "$ENV_FILE" ] || { echo 'deployment is not initialized' >&2; exit 1; }
NETWORK=$(sed -n 's/^SERVICES_NETWORK=//p' "$ENV_FILE" | tail -n 1)
case "$NETWORK" in
  ''|*[!a-zA-Z0-9_.-]*) echo 'configured deployment network is invalid' >&2; exit 1 ;;
esac

deployment_lock_lifecycle "$ROOT"
docker compose version >/dev/null 2>&1 || { echo 'docker compose plugin is required' >&2; exit 1; }

if [ "$PURGE_DATA" = true ] && ! deployment_is_development; then
  docker inspect --type=image docker.io/alpine:3.22.0 >/dev/null 2>&1 || {
    echo 'release helper image is unavailable locally: docker.io/alpine:3.22.0' >&2
    exit 1
  }
fi

compose() { docker compose "$@"; }

down_compose() {
  env_file=$1 compose_file=$2
  [ -f "$compose_file" ] || return 0
  if [ -f "$env_file" ]; then
    compose --env-file "$env_file" -f "$compose_file" down --remove-orphans
  else
    compose -f "$compose_file" down --remove-orphans
  fi
}

down_compose "$ENV_FILE" "$ENTRY_COMPOSE_FILE"
# Freeze the executor before removing application containers and generated state.
if [ -f "$CORE_ENV_FILE" ] && [ -f "$PANEL_COMPOSE_FILE" ]; then
  compose --env-file "$CORE_ENV_FILE" -f "$PANEL_COMPOSE_FILE" stop
fi
stop_native_application_runtimes "$CORE_ENV_FILE" "$ROOT/services/runtime/native-resume.json" remove
if [ -d "$ROOT/apps/compose" ]; then
  application_runtime_compose_files "$ROOT" | while IFS= read -r compose_file; do
    runtime_root=$(application_runtime_root_for_compose "$ROOT" "$compose_file")
    if application_runtime_is_native "$ROOT" "$compose_file"; then continue; fi
    down_compose "$runtime_root/.env" "$compose_file"
  done
fi
if [ -d "$ROOT/services/runtime/core/compose" ]; then
  find "$ROOT/services/runtime/core/compose" -name docker-compose.yaml -type f -print | sort -r | while IFS= read -r compose_file; do
    down_compose "$CORE_ENV_FILE" "$compose_file"
  done
fi
down_compose "$ENV_FILE" "$FOUNDATION_COMPOSE_FILE"
down_compose "$ENV_FILE" "$APM_COMPOSE_FILE"

rm -f "$ROOT/services/runtime/native-resume.json"

if docker network inspect "$NETWORK" >/dev/null 2>&1; then
  docker network rm "$NETWORK"
fi

if [ "$PURGE_DATA" = true ]; then
  cleanup_targets='/services/data /services/secret /services/log /services/temp /services/runtime /services/.env'
  set -- --rm --user 0 --volume "$ROOT/services:/services"
  if [ -d "$ROOT/apps" ]; then
    cleanup_targets="$cleanup_targets /apps/runtime /apps/config /apps/compose /apps/data /apps/log /apps/temp"
    set -- "$@" --volume "$ROOT/apps:/apps"
  fi
  if ! deployment_is_development; then
    set -- --pull=never "$@"
  fi
  docker run "$@" docker.io/alpine:3.22.0 sh -eu -c "rm -rf $cleanup_targets"
fi
