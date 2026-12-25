#!/bin/sh

# Deployment prepares foundation storage before starting Base. Base and ORM
# connection admission never provision namespaces or repair credentials/grants.

# Deliver only the database section, never foundation initialization data or
# CAS private capabilities. Base enforces read-only control access by runtime
# role; a separate PostgreSQL login is not required.
deployment_materialize_control_database_binding() (
  set -eu
  config_root=$1
  secret_root=$2
  deployment_root=$3
  source="$config_root/base/application.toml"
  destination="$secret_root/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a"
  manifest="$deployment_root/magicPanel/cas.json"
  [ -f "$source" ] && [ -f "$manifest" ] || {
    echo 'runtime control database deployment inputs are unavailable' >&2
    exit 1
  }
  umask 077
  mkdir -p "$destination"
  if [ ! -e "$destination/native-dependencies" ]; then
    (set -C; printf '%s\n' '{"apiVersion":"magic.native-dependencies/v1","entries":[]}' > "$destination/native-dependencies")
  fi
  if [ ! -e "$destination/builtin-runtime-images" ]; then
    (set -C; printf '%s\n' '{"apiVersion":"magic.builtin-runtime-images/v1","images":{}}' > "$destination/builtin-runtime-images")
  fi
  temporary=$(mktemp "$destination/.runtime-control-database.XXXXXX")
  manifest_temporary=$(mktemp "$deployment_root/magicPanel/.cas-control-database.XXXXXX")
  trap 'rm -f "$temporary" "$manifest_temporary"' EXIT HUP INT TERM
  awk '
    /^[[:space:]]*\[database\][[:space:]]*$/ { active=1; found=1; print; next }
    /^[[:space:]]*\[/ { active=0 }
    active { print }
    END { if (!found) exit 1 }
  ' "$source" > "$temporary" || {
    echo 'foundation control database section is unavailable' >&2
    exit 1
  }
  chmod 600 "$temporary"
  jq '
    .runtimeSecurityBindings =
      ((.runtimeSecurityBindings // [] | map(select(.runtimeBinding != "runtimeControlDatabase" and .runtimeBinding != "nativeDependencies" and .runtimeBinding != "builtinRuntimeImages"))) +
       [{key:"runtime-control-database",runtimeBinding:"runtimeControlDatabase",secretRef:"runtime-control-database",mode:"secretRef"},
        {key:"native-dependencies",runtimeBinding:"nativeDependencies",secretRef:"native-dependencies",mode:"secretRef"},
        {key:"builtin-runtime-images",runtimeBinding:"builtinRuntimeImages",secretRef:"builtin-runtime-images",mode:"secretRef"}])
  ' "$manifest" > "$manifest_temporary"
  chmod 600 "$manifest_temporary"
  mv "$temporary" "$destination/runtime-control-database"
  mv "$manifest_temporary" "$manifest"
)

deployment_wait_postgres() {
  deadline=${1:-120}
  elapsed=0
  while [ "$elapsed" -lt "$deadline" ]; do
    # The image's temporary init server accepts socket connections before the
    # database/bootstrap finishes and before TCP is listening. Require the same
    # TCP route used by foundation account checks and a real authenticated read.
    if [ "$(docker exec postgres sh -c '
      export PGPASSWORD="$POSTGRES_PASSWORD" PGCONNECT_TIMEOUT=2
      exec psql -X -q -w -v ON_ERROR_STOP=1 -h postgres -U "$POSTGRES_USER" -d "$POSTGRES_DB" -Atqc "SELECT 1"
    ' 2>/dev/null)" = 1 ]; then
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done
  echo 'postgres did not become ready for authenticated TCP access to the configured database' >&2
  docker logs postgres --tail 100 >&2 || true
  return 1
}

deployment_ensure_foundation_schema() {
  expected_database=$1
  contract_database=$2
  schema_name=$3
  contract_source=$4

  [ -n "$contract_database" ] || {
    echo "foundation database contract is missing dbName: $contract_source" >&2
    return 1
  }
  [ "$contract_database" = "$expected_database" ] || {
    echo "foundation database contract targets unavailable database $contract_database: $contract_source" >&2
    return 1
  }
  [ -n "$schema_name" ] || {
    echo "foundation database contract is missing schemaName: $contract_source" >&2
    return 1
  }
  if ! expr "$schema_name" : '[A-Za-z_][A-Za-z0-9_]*$' >/dev/null; then
    echo "foundation database schema name is invalid: $contract_source" >&2
    return 1
  fi

  # Syntax check only. The deployment owner performs preparation explicitly
  # through deployment_prepare_foundation_storage before Base starts.
  return 0
}

deployment_ensure_foundation_schemas() {
  config_root=$1
  expected_database=$2
  base_config="$config_root/base/application.toml"

  [ -f "$base_config" ] || {
    echo "magicBase foundation configuration is unavailable: $base_config" >&2
    return 1
  }
  base_database=$(sed -n 's/^[[:space:]]*dbName[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$base_config")
  base_schema=$(sed -n 's/^[[:space:]]*schemaName[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$base_config")
  deployment_ensure_foundation_schema "$expected_database" "$base_database" "$base_schema" "$base_config"

  for manifest in "$config_root"/base/bootstrap/*/app.json; do
    [ -f "$manifest" ] || continue
    manifest_contract=$(tr '\n' ' ' < "$manifest")
    storage_required=$(printf '%s\n' "$manifest_contract" | sed -n 's/.*"storageRequired"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p')
    [ "$storage_required" = true ] || continue
    application_database=$(printf '%s\n' "$manifest_contract" | sed -n 's/.*"dbName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    application_schema=$(printf '%s\n' "$manifest_contract" | sed -n 's/.*"schemaName"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
    deployment_ensure_foundation_schema "$expected_database" "$application_database" "$application_schema" "$manifest"
  done
}

# Called only after PostgreSQL is ready and before starting foundation Base.
deployment_prepare_foundation_storage() (
  set -eu
  deployment_root=$1
  config_root=$2
  env_file=$3
  expected_database=$(sed -n 's/^POSTGRES_DATABASE=//p' "$env_file" | tail -n 1)
  [ -n "$expected_database" ] || { echo 'foundation database identity is unavailable' >&2; exit 1; }
  python3 -B "$deployment_root/scripts/foundation_storage.py" "$config_root" "$expected_database"
)

# Capture the deployed tags and immutable digests together. The tag must still
# resolve to the exact image ID running in the foundation container.
deployment_publish_builtin_runtime_images() (
  set -eu
  secret_root=$1
  runtime_root=$2
  destination="$secret_root/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a/builtin-runtime-images"
  base_id=$(docker inspect --format '{{.Image}}' magicbase) || exit 1
  gateway_id=$(docker inspect --format '{{.Image}}' magicgateway) || exit 1
  base_tag=$(docker inspect --format '{{.Config.Image}}' magicbase) || exit 1
  gateway_tag=$(docker inspect --format '{{.Config.Image}}' magicgateway) || exit 1
  printf '%s\n' "$base_tag" | grep -Eq '^(docker\.io/)?muidea/magicbase:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' || exit 1
  printf '%s\n' "$gateway_tag" | grep -Eq '^(docker\.io/)?muidea/magicgateway:[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$' || exit 1
  [ "$(docker image inspect --format '{{.Id}}' "$base_tag")" = "$base_id" ] || exit 1
  [ "$(docker image inspect --format '{{.Id}}' "$gateway_tag")" = "$gateway_id" ] || exit 1
  deployment_validate_image_resolution_policy || exit 1
  if [ "${MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY:-pull}" = local ]; then
    require_development_mode 'local built-in runtime images' || exit 1
    if printf '%s\n' "$base_id" "$gateway_id" | grep -qEv '^sha256:[0-9a-f]{64}$'; then
      echo 'local built-in runtime image ID is invalid' >&2
      exit 1
    fi
    base_ref="$base_tag@$base_id"
    gateway_ref="$gateway_tag@$gateway_id"
  elif ! deployment_is_development; then
    # Prepared release images can carry a config ID (build/load) or a registry
    # manifest digest. In both cases the complete release lock is authoritative;
    # a local mutable tag alone never authorizes publication.
    release_root=${3:-}
    [ -n "$release_root" ] || { echo 'release root is required for built-in image publication' >&2; exit 1; }
    lock_sha256=$(sha256sum "$release_root/services/images.lock.json") || exit 1
    deployment_validate_image_lock "$release_root" || exit 1
    locked_digest() {
      jq -er --arg address "$1" --arg running "$2" '
        [.images[] | select((.reference + ":" + .tag | sub("^docker.io/"; "")) == ($address | sub("^docker.io/"; "")))] |
        if length == 1 then
          if (.[0].manifestDigest // "") != "" and .[0].manifestDigest == $running then
            .[0].manifestDigest
          else
            .[0].digest
          end
        else
          error("built-in image lock entry is missing or ambiguous")
        end
      ' "$release_root/services/images.lock.json"
    }
    base_ref="$base_tag@$(locked_digest "$base_tag" "$base_id")" || exit 1
    gateway_ref="$gateway_tag@$(locked_digest "$gateway_tag" "$gateway_id")" || exit 1
    [ "$(sha256sum "$release_root/services/images.lock.json")" = "$lock_sha256" ] || exit 1
  else
    base_inspect=$(docker image inspect "$base_id") || exit 1
    base_ref=$(printf '%s\n' "$base_inspect" | jq -r '.[0].RepoDigests // [] | map(select(test("^(docker\\.io/)?muidea/magicbase@sha256:[0-9a-f]{64}$"))) | sort | first // empty') || exit 1
    if [ -z "$base_ref" ]; then
      printf '%s\n' "$base_id" | grep -Eq '^sha256:[0-9a-f]{64}$' || { echo 'magicBase registry digest unavailable' >&2; exit 1; }
      base_ref="$base_tag@$base_id"
    fi
    gateway_inspect=$(docker image inspect "$gateway_id") || exit 1
    gateway_ref=$(printf '%s\n' "$gateway_inspect" | jq -r '.[0].RepoDigests // [] | map(select(test("^(docker\\.io/)?muidea/magicgateway@sha256:[0-9a-f]{64}$"))) | sort | first // empty') || exit 1
    if [ -z "$gateway_ref" ]; then
      printf '%s\n' "$gateway_id" | grep -Eq '^sha256:[0-9a-f]{64}$' || { echo 'magicGateway registry digest unavailable' >&2; exit 1; }
      gateway_ref="$gateway_tag@$gateway_id"
    fi
  fi
  [ "$(docker image inspect --format '{{.Id}}' "$base_tag")" = "$base_id" ] || exit 1
  [ "$(docker image inspect --format '{{.Id}}' "$gateway_tag")" = "$gateway_id" ] || exit 1
  umask 077
  temporary=$(mktemp "${destination}.XXXXXX") || exit 1
  trap 'rm -f "$temporary"' EXIT HUP INT TERM
  jq -n \
    --arg base "$base_tag@${base_ref##*@}" \
    --arg gateway "$gateway_tag@${gateway_ref##*@}" \
    '{apiVersion:"magic.builtin-runtime-images/v1",images:{magicBase:$base,magicGateway:$gateway}}' > "$temporary" || exit 1
  chmod 600 "$temporary" || exit 1
  if [ -f "$destination" ] && cmp -s "$temporary" "$destination"; then
    return 0
  fi
  mv "$temporary" "$destination" || exit 1
  panel_compose="$runtime_root/compose/magicPanel/docker-compose.yaml"
  if [ -f "$panel_compose" ] && grep -Fq ':/var/app/secret/runtime/security:ro' "$panel_compose"; then
    return 0
  fi
  # Single-file bind mounts must be recreated after atomic publication.
  docker compose --env-file "$runtime_root/.env" -f "$runtime_root/compose/magicPanel/docker-compose.yaml" up -d --pull never --no-build --force-recreate --no-deps
)
