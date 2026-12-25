#!/bin/sh

# Restores an initialized platform and every App runtime that remains installed.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
. "$ROOT/scripts/deployment-mode.sh"
. "$ROOT/scripts/foundation-database.sh"
. "$ROOT/scripts/runtime-traefik.sh"
. "$ROOT/scripts/deployment-tls.sh"
. "$ROOT/scripts/runtime-validation.sh"
. "$ROOT/scripts/runtime-instance.sh"
. "$ROOT/scripts/native-runtime-stop.sh"
. "$ROOT/scripts/native-runtime-start.sh"
. "$ROOT/scripts/application-runtime-layout.sh"
DEPLOYMENT_MODE=$(deployment_mode)
ENV_FILE="$ROOT/services/.env"
CORE_ENV_FILE="$ROOT/services/runtime/core/.env"
FOUNDATION_COMPOSE_FILE="$ROOT/services/compose/core/foundation/docker-compose.yaml"
ENTRY_COMPOSE_FILE="$ROOT/services/compose/entry/docker-compose.yaml"
OEM_RUNTIME_ROOT="$ROOT/services/runtime/oem"

command -v docker >/dev/null 2>&1 || { echo 'docker is required' >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo 'openssl is required' >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
[ "$#" -eq 0 ] || { echo 'this lifecycle entry takes no arguments' >&2; exit 2; }
[ -f "$ENV_FILE" ] || { echo 'deployment is not initialized; run ./initialize.sh first' >&2; exit 1; }
[ -f "$CORE_ENV_FILE" ] || { echo 'core runtime environment is unavailable; run ./initialize.sh first' >&2; exit 1; }

deployment_lock_lifecycle "$ROOT"

validate_runtime_materialization "$ROOT/services/runtime/platform/deployments" "$ROOT/services/runtime/core" core || {
  echo 'core runtime is incomplete; rerun ./initialize.sh with the same deployment mode before start.sh' >&2
  exit 1
}
validate_magicpanel_docker_runtime "$ROOT/services/runtime/core"
deployment_validate_base_mount_sources "$ROOT" "$ENV_FILE"
docker compose version >/dev/null 2>&1 || { echo 'docker compose plugin is required' >&2; exit 1; }

if [ "$DEPLOYMENT_MODE" != development ]; then
  LOCK_FILE="$ROOT/services/images.lock.json"
  [ -f "$LOCK_FILE" ] || { echo 'release image lock is unavailable; set MAGIC_DEPLOYMENT_MODE=development for development startup' >&2; exit 1; }
  deployment_validate_image_lock "$ROOT" "$LOCK_FILE"
fi

compose() { docker compose "$@"; }

manifest_check() {
  compose --profile installer --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
    --entrypoint /var/app/deployment-manifest-check magicinstaller "$@"
}

deployment_preflight_base_startup "$ROOT" "$ENV_FILE"

# Validate the complete materialized OEM package before starting any database
# or application. This makes a missing/tampered production mount a command
# failure instead of a later branding endpoint error.
compose --profile installer --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
  --entrypoint /var/app/oem-check magicinstaller "$OEM_RUNTIME_ROOT" >/dev/null

wait_ready() {
  service=$1 deadline=${2:-120} elapsed=0
  while [ "$elapsed" -lt "$deadline" ]; do
    if docker run --pull=never --rm --network "$SERVICES_NETWORK" docker.io/alpine:3.22.0 \
      wget -q -T 2 -O /dev/null "http://$service:8080/health/ready" >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done
  echo "$service did not become ready; no dependent stage will be accepted" >&2
  case "$service" in
    magicbase|magiccas)
      echo 'Base/CAS readiness includes candidate Schema checks. Preserve the operation receipt and inspect owner startup errors; update does not migrate incompatible storage. Do not reset data or regenerate credentials to bypass this failure.' >&2 ;;
  esac
  docker logs "$service" --tail 100 >&2 || true
  return 1
}

# Runtime Compose files deliberately use the selected tag (for example,
# muidea/magicpanel:master) so operators can see the image reference directly.
# Release starts prove that the prepared tag still resolves to the immutable
# image digest recorded by the deployment receipt/configuration. Development
# starts accept the current local tag without comparing recorded digests.
# update.sh persists refreshed image metadata into generated configuration;
# its own image-ID drift fences remain enforced during that update attempt.
verify_runtime_image() {
  [ "$DEPLOYMENT_MODE" != development ] || return 0
  runtime_root=$1 application=$2
  config_root=${3:-"$runtime_root/config"}
  application_config="$config_root/$application/application.toml"
  [ -f "$application_config" ] || return 0

  image=$(sed -n -E "s/^[[:space:]]*image[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"][[:space:]]*$/\1/p" "$application_config" | head -n 1)
  expected_digest=$(sed -n -E "s/^[[:space:]]*imageDigest[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"][[:space:]]*$/\1/p" "$application_config" | head -n 1)
  expected_manifest_digest=$(sed -n -E "s/^[[:space:]]*imageManifestDigest[[:space:]]*=[[:space:]]*['\"]([^'\"]*)['\"][[:space:]]*$/\1/p" "$application_config" | head -n 1)
  [ -n "$image" ] && [ -n "$expected_digest" ] || {
    echo "runtime image provenance is unavailable for $application" >&2
    return 1
  }

  identifiers=$(docker image inspect --format '{{.Id}}{{println}}{{range .RepoDigests}}{{println .}}{{end}}' "$image" 2>/dev/null) || {
    echo "release image is not prepared locally for $application: $image" >&2
    return 1
  }
  for identifier in $identifiers; do
    case "$identifier" in
      "$expected_digest"|*"@$expected_digest") return 0 ;;
    esac
    if [ -n "$expected_manifest_digest" ]; then
      case "$identifier" in
        "$expected_manifest_digest"|*"@$expected_manifest_digest") return 0 ;;
      esac
    fi
  done
  echo "release image digest mismatch for $application: $image does not match $expected_digest" >&2
  return 1
}

compose_up() {
  env_file=$1 compose_file=$2
  shift 2
  case "$(printf '%s' "${MAGIC_FORCE_RECREATE:-false}" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on) set -- --force-recreate "$@" ;;
    *)
      # Development follows the prepared local tag. Let Compose replace stale
      # containers when that tag changes; release startup preserves containers.
      [ "$DEPLOYMENT_MODE" = development ] || set -- --no-recreate "$@"
      ;;
  esac
  if [ -f "$env_file" ]; then
    compose --env-file "$env_file" -f "$compose_file" up -d --pull never --no-build "$@"
  else
    compose -f "$compose_file" up -d --pull never --no-build "$@"
  fi
}
compose_up_apm() {
  env_file=$1 compose_file=$2
  shift 2
  case "$(printf '%s' "${MAGIC_FORCE_RECREATE:-false}" | tr '[:upper:]' '[:lower:]')" in
    true|1|yes|on) set -- --force-recreate "$@" ;;
  esac
  # APM is an optional monitoring profile that initialize.sh does not start.
  # Omit --no-recreate so Compose reuses unchanged APM containers while still
  # replacing stale ones if compose definitions, user/mounts, or .env changed.
  # Release mode still validates every APM image via services/images.lock.json
  # and enforces --pull never --no-build.
  if [ -f "$env_file" ]; then
    compose --env-file "$env_file" -f "$compose_file" up -d --pull never --no-build "$@"
  else
    compose -f "$compose_file" up -d --pull never --no-build "$@"
  fi
}

start_apm_compose_directory() {
  env_file=$1 directory=$2
  [ -d "$directory" ] || return 0
  find "$directory" -name docker-compose.yaml -type f -print | sort | while IFS= read -r compose_file; do
    compose_up_apm "$env_file" "$compose_file"
  done
}

# The Gateway performs its first assignment refresh during process startup and
# therefore depends on the Panel control endpoint being ready.  Lexical file
# ordering starts magicGateway before magicPanel, which turns a healthy
# foundation into a restart loop.  Keep the platform control-plane barrier
# explicit: file service first, Panel ready, then Gateway ready, followed by
# the remaining stateless platform services.  Business application runtimes
# continue to use their own generated order and never become a hidden control
# dependency.
start_core_compose_directory() {
  env_file=$1
  directory=$2
  [ -d "$directory" ] || return 0

  started=' '
  start_core_application() {
    application=$1
    compose_file="$directory/$application/docker-compose.yaml"
    [ -f "$compose_file" ] || return 0
    # The core compose directory is one level below its runtime root
    # (services/runtime/core/compose).  Keep image provenance checks pointed
    # at services/runtime/core/config rather than the parent runtime bucket.
    verify_runtime_image "$directory/.." "$application"
    compose_up "$env_file" "$compose_file"
    started="$started$application "
    case "$application" in
      magicPanel) wait_ready magicpanel ;;
      magicGateway) wait_ready magicgateway ;;
    esac
  }

  # Panel must be ready before Gateway's initial Runner snapshot; the file
  # service is independent but is cheap to start first for the platform set.
  start_core_application magicFile
  start_core_application magicPanel
  start_core_application magicGateway
  start_core_application magicWebPortal

  find "$directory" -mindepth 2 -maxdepth 2 -name docker-compose.yaml -type f -print | sort | while IFS= read -r compose_file; do
    application=$(basename "$(dirname "$compose_file")")
    case "$started" in
      *" $application "*) continue ;;
    esac
    verify_runtime_image "$directory/.." "$application"
    compose_up "$env_file" "$compose_file"
  done
}

start_application_runtimes() {
  [ -d "$ROOT/apps/compose" ] || return 0
  application_runtime_compose_files "$ROOT" | while IFS= read -r compose_file; do
    runtime_root=$(application_runtime_root_for_compose "$ROOT" "$compose_file")
    application=$(basename "$(dirname "$compose_file")")
    if application_runtime_is_native "$ROOT" "$compose_file"; then continue; fi
    env_file="$runtime_root/.env"
    namespace=$(basename "$(dirname "$runtime_root")")
    application_uuid=$(basename "$runtime_root")
    verify_runtime_image "$runtime_root" "$application" "$ROOT/apps/config/$namespace/$application_uuid"
    compose_up "$env_file" "$compose_file"
  done
}

SERVICES_NETWORK=$(sed -n 's/^SERVICES_NETWORK=//p' "$ENV_FILE" | tail -n 1)
[ -n "$SERVICES_NETWORK" ] || { echo 'SERVICES_NETWORK is unavailable' >&2; exit 1; }
DOMAIN_NAME=$(sed -n 's/^DOMAIN_NAME=//p' "$ENV_FILE" | tail -n 1)
[ -n "$DOMAIN_NAME" ] || { echo 'DOMAIN_NAME is unavailable' >&2; exit 1; }
deployment_validate_tls "$DOMAIN_NAME" "$ROOT/services/secret/tls"

deployment_validate_traefik_runtime "$ROOT/services/runtime" "$ROOT/services/secret/tls"

compose_up "$ENV_FILE" "$FOUNDATION_COMPOSE_FILE" postgres
deployment_wait_postgres
compose_up "$ENV_FILE" "$FOUNDATION_COMPOSE_FILE" magicbase magiccas
wait_ready magicbase
wait_ready magiccas
start_core_compose_directory "$CORE_ENV_FILE" "$ROOT/services/runtime/core/compose"
if [ "$DEPLOYMENT_MODE" = development ] && [ -f "$ROOT/services/runtime/core/compose/magicPanel/docker-compose.yaml" ]; then
  deployment_publish_builtin_runtime_images "$ROOT/services/secret" "$ROOT/services/runtime/core"
  wait_ready magicpanel
fi
start_native_application_runtimes "$CORE_ENV_FILE" "$ROOT/services/runtime/native-resume.json"
start_application_runtimes
compose_up "$ENV_FILE" "$ENTRY_COMPOSE_FILE"

prepare_apm_directories() {
  for relative in services/data/prometheus services/data/grafana; do
    directory="$ROOT/$relative"
    [ ! -L "$directory" ] || { echo "APM data directory is redirected: $directory" >&2; return 1; }
    mkdir -p "$directory"
    [ -w "$directory" ] && [ -x "$directory" ] || {
      echo "APM data directory is not writable by the deployment operator: $directory" >&2
      return 1
    }
  done
}

case "${ENABLE_APM:-false}" in
  true|1|yes|on)
    prepare_apm_directories
    start_apm_compose_directory "$ENV_FILE" "$ROOT/services/compose/apm"
    ;;
esac
