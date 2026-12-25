#!/bin/sh

# Recreates only generated state. Immutable platform and App declarations are
# retained so the next initialize uses the same desired deployment.
set -eu

if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && [ "${MAGIC_DEPLOYMENT_USER_HANDOFF:-}" != 1 ]; then
  exec sudo -E -H -u "$SUDO_USER" env MAGIC_DEPLOYMENT_USER_HANDOFF=1 "$0" "$@"
fi

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
. "$ROOT/scripts/deployment-mode.sh"
. "$ROOT/scripts/deployment-domain.sh"
. "$ROOT/scripts/deployment-oem.sh"
deployment_set_lifecycle_image_policy reset
SERVICES_ENV="$ROOT/services/.env"
OEM_RUNTIME_ROOT="$ROOT/services/runtime/oem"
DEFAULT_OEM_CONFIG="$ROOT/services/oem/oem.json"
FOUNDATION_COMPOSE_FILE="$ROOT/services/compose/core/foundation/docker-compose.yaml"
RESET_OEM_ROOT=
RESET_INITIALIZE=

cleanup_reset_inputs() {
  [ -z "$RESET_OEM_ROOT" ] || rm -rf "$RESET_OEM_ROOT"
  [ -z "$RESET_INITIALIZE" ] || rm -f "$RESET_INITIALIZE"
}
trap cleanup_reset_inputs EXIT HUP INT TERM

command -v docker >/dev/null 2>&1 || { echo 'docker is required' >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
command -v sha256sum >/dev/null 2>&1 || { echo 'sha256sum is required' >&2; exit 1; }
command -v readlink >/dev/null 2>&1 || { echo 'readlink is required' >&2; exit 1; }
compose() { docker compose "$@"; }

env_value() { sed -n "s/^$1=//p" "$2" | tail -n 1; }

case "${1:-}" in
  -h|--help) echo "Usage: $0"; exit 0 ;;
  "") ;;
  *) echo "unknown option: $1" >&2; exit 1 ;;
esac

# reset removes generated state before invoking initialize.sh. Snapshot and
# parse the whole initialization entrypoint up front so a concurrent edit
# cannot change the script between preflight and the final invocation.
deployment_lock_lifecycle "$ROOT"
RESET_INITIALIZE=$(mktemp "$ROOT/.reset-initialize.XXXXXX")
cp "$ROOT/initialize.sh" "$RESET_INITIALIZE"
chmod 700 "$RESET_INITIALIZE"
if ! sh -n "$RESET_INITIALIZE"; then
  echo 'initialization entrypoint syntax preflight failed; deployment state was not reset' >&2
  exit 1
fi

# reset removes services/.env, so retain deployment identity that must survive
# regeneration unless the operator supplied an explicit environment override.
if [ -f "$SERVICES_ENV" ]; then
  if [ -z "${DOMAIN:-}" ]; then
    DOMAIN=$(env_value DOMAIN_NAME "$SERVICES_ENV")
    export DOMAIN
  fi
  if [ -z "${SERVICES_NETWORK:-}" ]; then
    SERVICES_NETWORK=$(env_value SERVICES_NETWORK "$SERVICES_ENV")
    export SERVICES_NETWORK
  fi
fi
if [ -n "${DOMAIN:-}" ]; then
  DOMAIN=$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')
  deployment_validate_domain "$DOMAIN"
  export DOMAIN
fi

# Preserve the active OEM identity. Invalid existing inputs stop reset before
# any teardown; never silently replace them with packaged defaults.
RESET_OEM_CONFIG=$(deployment_select_reset_oem_config "$OEM_RUNTIME_ROOT/oem.json" "$DEFAULT_OEM_CONFIG")
docker compose version >/dev/null 2>&1 || { echo 'docker compose plugin is required' >&2; exit 1; }
if [ "$RESET_OEM_CONFIG" = "$OEM_RUNTIME_ROOT/oem.json" ]; then
  RESET_OEM_ROOT=$(mktemp -d "$ROOT/.reset-oem.XXXXXX")
  cp -R "$OEM_RUNTIME_ROOT"/. "$RESET_OEM_ROOT"/
  [ -f "$SERVICES_ENV" ] || { echo 'deployment environment is unavailable for OEM preflight' >&2; exit 1; }
  compose --profile installer --env-file "$SERVICES_ENV" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
    --entrypoint /var/app/oem-check magicinstaller "$RESET_OEM_ROOT" >/dev/null
fi

# A release reset is destructive, so prove that the package and its imported
# images are complete before stopping services or deleting persistent state.
# initialize.sh validates the lock again at deployment time.
if ! deployment_is_development; then
  deployment_validate_image_lock "$ROOT"
fi

stop_compose() {
  env_file=$1 compose_file=$2
  [ -f "$compose_file" ] || return 0
  if [ -f "$env_file" ]; then
    compose --env-file "$env_file" -f "$compose_file" down --remove-orphans
  else
    compose -f "$compose_file" down --remove-orphans
  fi
}

. "$ROOT/scripts/native-runtime-stop.sh"
. "$ROOT/scripts/application-runtime-layout.sh"
echo 'Stopping deployment services...'
stop_compose "$SERVICES_ENV" "$ROOT/services/compose/entry/docker-compose.yaml"
# Freeze the executor before removing application containers and their state.
if [ -f "$ROOT/services/runtime/core/compose/magicPanel/docker-compose.yaml" ]; then
  compose --env-file "$ROOT/services/runtime/core/.env" -f "$ROOT/services/runtime/core/compose/magicPanel/docker-compose.yaml" stop
fi
stop_native_application_runtimes "$ROOT/services/runtime/core/.env" "$ROOT/services/runtime/native-resume.json" remove
if [ -d "$ROOT/apps/compose" ]; then
  application_runtime_compose_files "$ROOT" | while IFS= read -r compose_file; do
    runtime_root=$(application_runtime_root_for_compose "$ROOT" "$compose_file")
    application=$(basename "$(dirname "$compose_file")")
    if application_runtime_is_native "$ROOT" "$compose_file"; then continue; fi
    stop_compose "$runtime_root/.env" "$compose_file"
  done
fi
if [ -d "$ROOT/services/runtime/core/compose" ]; then
  find "$ROOT/services/runtime/core/compose" -name docker-compose.yaml -type f -print | sort -r | while IFS= read -r compose_file; do
    stop_compose "$ROOT/services/runtime/core/.env" "$compose_file"
  done
fi
stop_compose "$SERVICES_ENV" "$ROOT/services/compose/core/foundation/docker-compose.yaml"
stop_compose "$SERVICES_ENV" "$ROOT/services/compose/apm/docker-compose.yaml"

echo 'Removing deployment runtime data and credentials...'
if deployment_is_development; then
  docker run --rm --user 0 \
    --volume "$ROOT/services:/services" \
    --volume "$ROOT/apps:/apps" \
    docker.io/alpine:3.22.0 \
    sh -eu -c 'rm -rf /services/data /services/secret /services/log /services/temp /services/runtime /services/.env /apps/runtime /apps/config /apps/compose /apps/data /apps/log /apps/temp'
else
  docker run --pull=never --rm --user 0 \
    --volume "$ROOT/services:/services" \
    --volume "$ROOT/apps:/apps" \
    docker.io/alpine:3.22.0 \
    sh -eu -c 'rm -rf /services/data /services/secret /services/log /services/temp /services/runtime /services/.env /apps/runtime /apps/config /apps/compose /apps/data /apps/log /apps/temp'
fi

echo 'Creating a fresh database and deployment plan...'
if deployment_is_development; then
  echo 'Development deployment mode enabled; reset will use latest image policy.'
else
  echo 'Release deployment mode enforced; reset will verify immutable image digests.'
fi
if [ -n "$RESET_OEM_ROOT" ]; then
  "$RESET_INITIALIZE" --oem "$RESET_OEM_ROOT/oem.json"
else
  "$RESET_INITIALIZE"
fi
