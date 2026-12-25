#!/bin/sh

# Initializes the complete core platform from immutable platform releases and
# deployment manifests. All mutable configuration is rendered below
# services/runtime; source manifests are never modified.
set -eu

# Docker is intentionally used without sudo by this deployment. When an
# operator invokes the entrypoint through sudo, immediately return to that
# operator before creating any host-side environment or secret files. Docker
# itself can still perform the privileged container operations it needs, while
# later start/update/release commands remain readable by the same operator.
if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "$SUDO_USER" != root ] && [ "${MAGIC_DEPLOYMENT_USER_HANDOFF:-}" != 1 ]; then
  exec sudo -E -H -u "$SUDO_USER" env MAGIC_DEPLOYMENT_USER_HANDOFF=1 "$0" "$@"
fi

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
. "$ROOT/scripts/deployment-mode.sh"
. "$ROOT/scripts/deployment-python.sh"
. "$ROOT/scripts/deployment-domain.sh"
. "$ROOT/scripts/deployment-tls.sh"
. "$ROOT/scripts/deployment-oem.sh"
. "$ROOT/scripts/image-refresh.sh"
. "$ROOT/scripts/foundation-database.sh"
. "$ROOT/scripts/log-retention.sh"
. "$ROOT/scripts/runtime-traefik.sh"
. "$ROOT/scripts/runtime-validation.sh"
. "$ROOT/scripts/deployment-legal.sh"
. "$ROOT/scripts/runtime-instance.sh"
DEPLOYMENT_MODE=$(deployment_mode)
deployment_set_lifecycle_image_policy initialize
FOUNDATION_COMPOSE_FILE="$ROOT/services/compose/core/foundation/docker-compose.yaml"
ENTRY_COMPOSE_FILE="$ROOT/services/compose/entry/docker-compose.yaml"
APM_COMPOSE_FILE="$ROOT/services/compose/apm/docker-compose.yaml"
ENV_FILE="$ROOT/services/.env"
ENV_TEMPLATE="$ROOT/services/.env.example"
CORE_RUNTIME_ROOT="$ROOT/services/runtime/core"
CORE_ENV_FILE="$CORE_RUNTIME_ROOT/.env"
RUNTIME_ENV_TEMPLATE="$ROOT/services/runtime.env.example"
FOUNDATION_CONFIG_ROOT="$ROOT/services/runtime/foundation/config"
PLATFORM_CONFIG_ROOT="$ROOT/services/runtime/platform/config"
RELEASE_ROOT="$ROOT/services/platform/releases"
SOURCE_DEPLOYMENT_ROOT="$ROOT/services/platform/deployments"
DEPLOYMENT_ROOT="$ROOT/services/runtime/platform/deployments"
OEM_RUNTIME_ROOT="$ROOT/services/runtime/oem"
DEFAULT_OEM_CONFIG="$ROOT/services/oem/oem.json"
SECRET_DIR="$ROOT/services/secret"

usage() {
  cat <<EOF
Usage: $0 [--oem OEM_JSON] [--domain BASE_DOMAIN]

  --oem OEM_JSON       Use a magic.oem/v1 product identity package. Asset
                       references are resolved below the package directory.
  --domain BASE_DOMAIN  Set the deployment base domain. Public hosts become
                        panel.BASE_DOMAIN and apm.BASE_DOMAIN.
                        Overrides the OEM baseDomain for this materialization.
EOF
}

DOMAIN_ARGUMENT=
DOMAIN_ARGUMENT_SET=false
OEM_CONFIG_ARGUMENT=$DEFAULT_OEM_CONFIG
while [ "$#" -gt 0 ]; do
  case "$1" in
    --oem)
      [ "$#" -ge 2 ] || { echo '--oem requires a value' >&2; exit 1; }
      OEM_CONFIG_ARGUMENT=$2
      shift 2
      ;;
    --oem=*)
      OEM_CONFIG_ARGUMENT=${1#--oem=}
      shift
      ;;
    --domain)
      [ "$#" -ge 2 ] || { echo '--domain requires a value' >&2; exit 1; }
      DOMAIN_ARGUMENT=$2
      DOMAIN_ARGUMENT_SET=true
      shift 2
      ;;
    --domain=*)
      DOMAIN_ARGUMENT=${1#--domain=}
      DOMAIN_ARGUMENT_SET=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
done

command -v docker >/dev/null 2>&1 || { echo 'docker is required' >&2; exit 1; }
command -v openssl >/dev/null 2>&1 || { echo 'openssl is required' >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
command -v readlink >/dev/null 2>&1 || { echo 'readlink is required' >&2; exit 1; }
deployment_require_python "$ROOT"

deployment_validate_oem "$OEM_CONFIG_ARGUMENT"
OEM_DOMAIN=$(deployment_oem_domain "$OEM_CONFIG_ARGUMENT")
deployment_validate_domain "$OEM_DOMAIN"
docker compose version >/dev/null 2>&1 || { echo 'docker compose plugin is required' >&2; exit 1; }

if [ "$DEPLOYMENT_MODE" != development ]; then
  deployment_validate_image_lock "$ROOT"
fi

compose() { docker compose "$@"; }

run_installer() {
  if [ "$DEPLOYMENT_MODE" = development ]; then
    compose --profile installer --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
      -e MAGIC_RUNTIME_IMAGE_POLICY=latest \
      -e MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY="${MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY:-pull}" magicinstaller "$@"
  else
    compose --profile installer --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
      magicinstaller "$@"
  fi
}

manifest_check() {
  compose --profile installer --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
    --entrypoint /var/app/deployment-manifest-check magicinstaller "$@"
}

oem_check() {
  compose --profile installer --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps \
    --entrypoint /var/app/oem-check magicinstaller "$1"
}

materialize_env() {
  file=$1 template=$2
  if [ ! -f "$file" ]; then
    [ -f "$template" ] || { echo "environment template not found: $template" >&2; exit 1; }
    mkdir -p "$(dirname "$file")"
    cp "$template" "$file"
  fi
  chmod 600 "$file"
}

env_value() { sed -n "s/^$1=//p" "$2" | tail -n 1; }

existing_env_value() {
  [ -f "$2" ] || return 0
  env_value "$1" "$2"
}

escape_sed() { printf '%s' "$1" | sed 's/[&|\\]/\\&/g'; }

require_numeric() {
  name=$1 value=$2
  case "$value" in
    ''|*[!0-9]*) echo "$name must be a numeric ID" >&2; exit 1 ;;
  esac
}

upsert_env_value() {
  key=$1 value=$2 file=$3
  escaped_value=$(escape_sed "$value")
  if grep -q "^$key=" "$file"; then
    sed -i "s|^$key=.*|$key=$escaped_value|" "$file"
  else
    printf '%s=%s\n' "$key" "$value" >> "$file"
  fi
}

# Create current bind-source roots as the deployment operator. Existing
# directories must already be usable; initialization does not repair old owners.
prepare_runtime_directories() {
  for relative in services/runtime/ingress services/runtime/traefik \
    services/data/system-settings services/data/prometheus services/data/grafana \
    apps/runtime apps/config apps/compose apps/data apps/log apps/temp \
    services/data services/log services/temp; do
    directory="$ROOT/$relative"
    [ ! -L "$directory" ] || { echo 'runtime root is redirected' >&2; return 1; }
    mkdir -p "$directory"
    [ -w "$directory" ] && [ -x "$directory" ] || { echo 'runtime root is not writable by the deployment operator' >&2; return 1; }
  done
  for service in cas magicFile magicPanel magicGateway magicWebPortal; do
    for category in data log temp; do
      directory="$ROOT/services/$category/$service"
      [ ! -L "$directory" ] || return 1
      mkdir -p "$directory"
      [ -w "$directory" ] && [ -x "$directory" ] || return 1
    done
  done
}

write_random_once() {
  file=$1
  [ -e "$file" ] && return 0
  umask 077
  openssl rand -base64 36 > "$file"
  chmod 600 "$file"
}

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

DEPLOYMENT_UID=$(id -u)
DEPLOYMENT_GID=$(id -g)
DOCKER_GID=$(stat -c '%g' /var/run/docker.sock)
require_numeric DEPLOYMENT_UID "$DEPLOYMENT_UID"
require_numeric DEPLOYMENT_GID "$DEPLOYMENT_GID"
require_numeric DOCKER_GID "$DOCKER_GID"

POSTGRES_ROOT=${POSTGRES_ROOT:-$(existing_env_value POSTGRES_ROOT "$ENV_FILE")}
POSTGRES_ROOT=${POSTGRES_ROOT:-postgres}
POSTGRES_ROOT_PASSWORD=${POSTGRES_ROOT_PASSWORD:-$(existing_env_value POSTGRES_ROOT_PASSWORD "$ENV_FILE")}
if [ -z "$POSTGRES_ROOT_PASSWORD" ] || [ "$POSTGRES_ROOT_PASSWORD" = CHANGE_ME ]; then
  POSTGRES_ROOT_PASSWORD=$(openssl rand -hex 32)
fi
POSTGRES_DATABASE=${POSTGRES_DATABASE:-$(existing_env_value POSTGRES_DATABASE "$ENV_FILE")}
POSTGRES_DATABASE=${POSTGRES_DATABASE:-magicplatform_db}
printf '%s\n' "$POSTGRES_DATABASE" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]{0,62}$' || {
  echo "invalid POSTGRES_DATABASE identifier: $POSTGRES_DATABASE" >&2
  exit 1
}
DEFAULT_NAMESPACE=${DEFAULT_NAMESPACE:-$(existing_env_value DEFAULT_NAMESPACE "$ENV_FILE")}
DEFAULT_NAMESPACE=${DEFAULT_NAMESPACE:-panel}
SERVICES_NETWORK=${SERVICES_NETWORK:-$(existing_env_value SERVICES_NETWORK "$ENV_FILE")}
SERVICES_NETWORK=${SERVICES_NETWORK:-network-mulife-vip}
if [ "$DOMAIN_ARGUMENT_SET" = true ]; then
  DOMAIN=$DOMAIN_ARGUMENT
elif [ -n "${DOMAIN:-}" ]; then
  DOMAIN=$DOMAIN
else
  DOMAIN=$OEM_DOMAIN
fi
DOMAIN=${DOMAIN:-$OEM_DOMAIN}
DOMAIN=$(printf '%s' "$DOMAIN" | tr '[:upper:]' '[:lower:]')
deployment_validate_domain "$DOMAIN"

deployment_lock_lifecycle "$ROOT"

# Verify all required local images in development mode before creating runtime
# directories, .env files, secrets, or Docker networks.
if [ "$DEPLOYMENT_MODE" = development ]; then
  images_file=$(mktemp)
  if ! deployment_collect_image_references "$images_file" "$ROOT" "$ENV_FILE" "$CORE_ENV_FILE" || \
     ! deployment_refresh_images "$images_file"; then
    rm -f "$images_file"
    echo 'development initialization never pulls registry images; run MAGIC_DEPLOYMENT_MODE=development ./update.sh --pull-only (or build/tag local images) first' >&2
    exit 1
  fi
  rm -f "$images_file"
fi

prepare_runtime_directories

materialize_env "$ENV_FILE" "$ENV_TEMPLATE"
materialize_env "$CORE_ENV_FILE" "$RUNTIME_ENV_TEMPLATE"

update_platform_env() {
  password=$(escape_sed "$POSTGRES_ROOT_PASSWORD")
  sed -i \
    -e "s|^CONFIG_PATH=.*|CONFIG_PATH=$ROOT/services/config|" \
    -e "s|^PLATFORM_CONFIG_PATH=.*|PLATFORM_CONFIG_PATH=$PLATFORM_CONFIG_ROOT|" \
    -e "s|^FOUNDATION_CONFIG_PATH=.*|FOUNDATION_CONFIG_PATH=$FOUNDATION_CONFIG_ROOT|" \
    -e "s|^SECRET_PATH=.*|SECRET_PATH=$ROOT/services/secret|" \
    -e "s|^DATA_PATH=.*|DATA_PATH=$ROOT/services/data|" \
    -e "s|^LOG_PATH=.*|LOG_PATH=$ROOT/services/log|" \
    -e "s|^TEMP_PATH=.*|TEMP_PATH=$ROOT/services/temp|" \
    -e "s|^WORKSPACE_ROOT_PATH=.*|WORKSPACE_ROOT_PATH=$ROOT|" \
    -e "s|^POSTGRES_ROOT=.*|POSTGRES_ROOT=$POSTGRES_ROOT|" \
    -e "s|^POSTGRES_ROOT_PASSWORD=.*|POSTGRES_ROOT_PASSWORD=$password|" \
    -e "s|^POSTGRES_DATABASE=.*|POSTGRES_DATABASE=$POSTGRES_DATABASE|" \
    -e "s|^DEFAULT_NAMESPACE=.*|DEFAULT_NAMESPACE=$DEFAULT_NAMESPACE|" \
    -e "s|^SERVICES_NETWORK=.*|SERVICES_NETWORK=$SERVICES_NETWORK|" \
    -e "s|^DOMAIN_NAME=.*|DOMAIN_NAME=$DOMAIN|" "$ENV_FILE"
  upsert_env_value DEPLOYMENT_UID "$DEPLOYMENT_UID" "$ENV_FILE"
  upsert_env_value DEPLOYMENT_GID "$DEPLOYMENT_GID" "$ENV_FILE"
  upsert_env_value DOCKER_GID "$DOCKER_GID" "$ENV_FILE"
  upsert_env_value PLATFORM_CONFIG_PATH "$PLATFORM_CONFIG_ROOT" "$ENV_FILE"
}

update_core_runtime_env() {
  sed -i \
    -e "s|^CONFIG_PATH=.*|CONFIG_PATH=$CORE_RUNTIME_ROOT/config|" \
    -e "s|^SECRET_PATH=.*|SECRET_PATH=$ROOT/services/secret|" \
    -e "s|^DATA_PATH=.*|DATA_PATH=$ROOT/services/data|" \
    -e "s|^LOG_PATH=.*|LOG_PATH=$ROOT/services/log|" \
    -e "s|^TEMP_PATH=.*|TEMP_PATH=$ROOT/services/temp|" \
    -e "s|^WORKSPACE_ROOT_PATH=.*|WORKSPACE_ROOT_PATH=$ROOT|" \
    -e "s|^APPS_NETWORK=.*|APPS_NETWORK=$SERVICES_NETWORK|" \
    -e "s|^DOMAIN_NAME=.*|DOMAIN_NAME=$DOMAIN|" "$CORE_ENV_FILE"
  upsert_env_value DEPLOYMENT_UID "$DEPLOYMENT_UID" "$CORE_ENV_FILE"
  upsert_env_value DEPLOYMENT_GID "$DEPLOYMENT_GID" "$CORE_ENV_FILE"
  upsert_env_value DOCKER_GID "$DOCKER_GID" "$CORE_ENV_FILE"
}

update_platform_env
update_core_runtime_env
deployment_materialize_legal_documents "$ROOT/services/config/legal" "$CORE_ENV_FILE"
deployment_render_platform_inputs \
  "$SOURCE_DEPLOYMENT_ROOT" \
  "$DEPLOYMENT_ROOT" \
  "$ROOT/services/config" \
  "$PLATFORM_CONFIG_ROOT" \
  "$DOMAIN"
deployment_materialize_oem "$OEM_CONFIG_ARGUMENT" "$OEM_RUNTIME_ROOT" "$DOMAIN"

rm -rf "$FOUNDATION_CONFIG_ROOT"
mkdir -p "$FOUNDATION_CONFIG_ROOT"
cp -R "$ROOT/services/config/base" "$FOUNDATION_CONFIG_ROOT/base"
cp -R "$ROOT/services/config/cas" "$FOUNDATION_CONFIG_ROOT/cas"
deployment_prepare_base_state "$ROOT"
deployment_prepare_log_retention "$ROOT/services/config" "$ROOT/services/data/system-settings"

mkdir -p "$SECRET_DIR/cas" "$SECRET_DIR/runtime/installer" "$SECRET_DIR/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a"
chmod 700 "$SECRET_DIR" "$SECRET_DIR/cas" "$SECRET_DIR/runtime" "$SECRET_DIR/runtime/installer" "$SECRET_DIR/runtime/security" "$SECRET_DIR/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a"
write_random_once "$SECRET_DIR/cas/private-storage-access-key"
write_random_once "$SECRET_DIR/cas/bootstrap-admin-password"
write_random_once "$SECRET_DIR/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a/bff-private-storage"
deployment_write_receipt_master "$SECRET_DIR/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a/runtime-receipt"
deployment_materialize_tls "$DOMAIN" "$SECRET_DIR/tls" "$ROOT/scripts/reload-traefik-tls.sh"
if [ ! -e "$SECRET_DIR/cas/oidc-rs256.pem" ]; then
  umask 077
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$SECRET_DIR/cas/oidc-rs256.pem"
  chmod 600 "$SECRET_DIR/cas/oidc-rs256.pem"
fi

DB_NAME_ESCAPED=$(escape_sed "$POSTGRES_DATABASE")
DB_USER_ESCAPED=$(escape_sed "$POSTGRES_ROOT")
DB_PASSWORD_ESCAPED=$(escape_sed "$POSTGRES_ROOT_PASSWORD")
BASE_CONFIG="$FOUNDATION_CONFIG_ROOT/base/application.toml"
# The checker runs through foundation Compose, which consumes this external network.
if ! docker network inspect "$SERVICES_NETWORK" >/dev/null 2>&1; then
  docker network create "$SERVICES_NETWORK" --driver bridge >/dev/null
fi

manifest_check --format=foundation-action-key-prepare \
  --base-source="$ROOT/services/config/base" --base-config="$FOUNDATION_CONFIG_ROOT/base" \
  --runtime-secret="$SECRET_DIR/runtime" "$RELEASE_ROOT" "$DEPLOYMENT_ROOT"
sed -i \
  -e "s|^dbName = .*|dbName = \"$DB_NAME_ESCAPED\"|" \
  -e "s|^username = .*|username = \"$DB_USER_ESCAPED\"|" \
  -e "s|^password = .*|password = \"$DB_PASSWORD_ESCAPED\"|" "$BASE_CONFIG"
for app_manifest in "$FOUNDATION_CONFIG_ROOT"/base/bootstrap/*/app.json; do
  [ -f "$app_manifest" ] || continue
  sed -i \
    -e "s|\"dbName\": \"[^\"]*\"|\"dbName\": \"$DB_NAME_ESCAPED\"|" \
    -e "s|\"username\": \"[^\"]*\"|\"username\": \"$DB_USER_ESCAPED\"|" \
    -e "s|\"password\": \"[^\"]*\"|\"password\": \"$DB_PASSWORD_ESCAPED\"|" "$app_manifest"
done

deployment_materialize_control_database_binding "$FOUNDATION_CONFIG_ROOT" "$SECRET_DIR" "$DEPLOYMENT_ROOT"

# Database instance credentials are environment secrets. Keep the source
# deployment declaration blank and materialize them only into the generated,
# owner-readable runtime deployment consumed by the installer. The instance
# seed supplies the current installation; updates never replay these rows.
PANEL_DATABASE_INSTANCE_DATA="$DEPLOYMENT_ROOT/magicPanel/data/instance.json"
[ -f "$PANEL_DATABASE_INSTANCE_DATA" ] || {
  echo "magicPanel database instance deployment data is unavailable: $PANEL_DATABASE_INSTANCE_DATA" >&2
  exit 1
}
sed -i \
	-e "s|\"administrator\": \"[^\"]*\"|\"administrator\": \"$DB_USER_ESCAPED\"|" \
  -e "s|\"password\": \"[^\"]*\"|\"password\": \"$DB_PASSWORD_ESCAPED\"|" \
  "$PANEL_DATABASE_INSTANCE_DATA"
chmod 600 "$PANEL_DATABASE_INSTANCE_DATA"

CAS_CONFIG="$FOUNDATION_CONFIG_ROOT/cas/application.toml"
CAS_PUBLIC_ISSUER=$(escape_sed "https://panel.$DOMAIN")
CAS_PUBLIC_BASE_URL=$(escape_sed "https://panel.$DOMAIN/api/v1/cas")
sed -i \
  -e "s|^issuer = .*|issuer = \"$CAS_PUBLIC_ISSUER\"|" \
  -e "s|^baseURL = .*|baseURL = \"$CAS_PUBLIC_BASE_URL\"|" "$CAS_CONFIG"

deployment_materialize_traefik_dynamic \
  "$ROOT/services/config/traefik/dynamic" \
  "$PLATFORM_CONFIG_ROOT/traefik/dynamic" \
  "$ROOT/services/runtime/traefik" \
  "$ROOT/services/secret/tls" "$DOMAIN"

cd "$ROOT"

# The shell contract closes paths and JSON fields before materialization. The
# checker supplied by the deployment image additionally validates actual image
# media types and dimensions, so an invalid OEM package fails before any
# foundation service or application container is started.
oem_check "$OEM_RUNTIME_ROOT"

PREFLIGHT=$(manifest_check "$RELEASE_ROOT" "$DEPLOYMENT_ROOT")
PLAN_DIGEST=$(printf '%s\n' "$PREFLIGHT" | sed -n 's/.*digest=\([0-9a-f][0-9a-f]*\).*/\1/p' | tail -n 1)
[ -n "$PLAN_DIGEST" ] || { echo "deployment preflight did not return a plan digest" >&2; exit 1; }
BASE_RUNTIME_STARTUP=$(manifest_check --format=runtime-startup --instance=platform-base "$RELEASE_ROOT" "$DEPLOYMENT_ROOT")
BASE_INITIALIZATION=$(manifest_check --format=runtime-initialization --instance=platform-base "$RELEASE_ROOT" "$DEPLOYMENT_ROOT")
deployment_materialize_base_startup "$BASE_RUNTIME_STARTUP" "$FOUNDATION_CONFIG_ROOT/base" "$SECRET_DIR/runtime" "$BASE_INITIALIZATION" \
  "$SECRET_DIR/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a/runtime-receipt"
deployment_materialize_entity_change_callback_token "$SECRET_DIR/runtime"
deployment_preflight_base_startup "$ROOT" "$ENV_FILE"

if [ "$DEPLOYMENT_MODE" = development ]; then
  images_file=$(mktemp)
  deployment_collect_image_references "$images_file" "$ROOT" "$ENV_FILE" "$CORE_ENV_FILE"
  IMAGE_LINES=$(manifest_check --format=image-lines "$RELEASE_ROOT" "$DEPLOYMENT_ROOT")
  while IFS='	' read -r application image digest; do
    [ -n "$image" ] || continue
    printf 'Checking deployment image: %s (%s)\n' "$application" "$digest"
    printf '%s\n' "$image" >> "$images_file"
  done <<EOF
$IMAGE_LINES
EOF
  if ! deployment_refresh_images "$images_file"; then
    rm -f "$images_file"
    echo 'development initialization never pulls registry images; run MAGIC_DEPLOYMENT_MODE=development ./update.sh --pull-only (or build/tag local images) first' >&2
    exit 1
  fi
  rm -f "$images_file"
fi

if [ "$DEPLOYMENT_MODE" = development ]; then
  compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" up -d --pull never --no-build --force-recreate postgres
else
  compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" up -d --pull never --no-build postgres
fi
deployment_wait_postgres
deployment_prepare_foundation_storage "$ROOT" "$FOUNDATION_CONFIG_ROOT" "$ENV_FILE"
if [ "$DEPLOYMENT_MODE" = development ]; then
  compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" up -d --pull never --no-build --force-recreate --no-deps magicbase
else
  compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" up -d --pull never --no-build --no-deps magicbase
fi
wait_ready magicbase
if [ "$DEPLOYMENT_MODE" = development ]; then
  compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" up -d --pull never --no-build --force-recreate magiccas
else
  compose --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" up -d --pull never --no-build magiccas
fi
wait_ready magiccas

DEPLOYMENT_PLAN_DIGEST="$PLAN_DIGEST" compose --profile bootstrap --env-file "$ENV_FILE" -f "$FOUNDATION_COMPOSE_FILE" run --pull never --rm --no-deps magiccas-bootstrap
run_installer \
  --action=deploy \
  --release-root "$RELEASE_ROOT" \
  --deployment-root "$DEPLOYMENT_ROOT" \
  --base-service http://magicbase:8080 \
  --cas-service http://magiccas:8080 \
  --file-service http://magicfile:8080

deployment_publish_builtin_runtime_images "$ROOT/services/secret" "$CORE_RUNTIME_ROOT" "$ROOT"
wait_ready magicpanel

validate_runtime_materialization "$DEPLOYMENT_ROOT" "$CORE_RUNTIME_ROOT" core || {
  echo 'core runtime materialization failed; initialization is incomplete' >&2
  echo 'check the magicinstaller output above, then rerun initialize.sh with the same deployment mode' >&2
  exit 1
}

# The generated static config is a file bind; recreate ingress so a repeated
# initialization also applies a changed TLS mode and opens the current file.
compose --env-file "$ENV_FILE" -f "$ENTRY_COMPOSE_FILE" up -d --pull never --no-build --force-recreate

# Clear any leftover APM containers from a previous deployment or .env so
# a subsequent ENABLE_APM=true ./start.sh recreates them with the current
# compose definition, deployment user, mounts, and PostgreSQL credentials.
if [ -f "$APM_COMPOSE_FILE" ]; then
  compose --env-file "$ENV_FILE" -f "$APM_COMPOSE_FILE" down --remove-orphans
fi

echo "Initialization complete. Login account: platform-admin"
echo "Its generated password is stored only in $SECRET_DIR/cas/bootstrap-admin-password (mode 0600)."
