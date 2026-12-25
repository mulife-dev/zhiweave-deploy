#!/bin/sh

# Validates the generated runtime contract for every declared deployment.
# The installer owns these artifacts; deployment scripts must not report
# success when the installer exits without materializing them.
validate_runtime_materialization() {
  deployment_root=$1
  runtime_root=$2
  scope=${3:-runtime}
  declared=0
  missing=0

  for app_manifest in "$deployment_root"/*/app.json; do
    [ -f "$app_manifest" ] || continue
    declared=$((declared + 1))
    application=$(basename "$(dirname "$app_manifest")")

    for artifact in \
      "$runtime_root/config/$application/application.toml" \
      "$runtime_root/compose/$application/docker-compose.yaml" \
      "$runtime_root/deployments/$application/record.json"; do
      if [ ! -f "$artifact" ]; then
        echo "$scope runtime artifact is unavailable: $artifact" >&2
        missing=$((missing + 1))
      fi
    done
  done

  if [ "$declared" -eq 0 ]; then
    echo "$scope deployment declarations are unavailable: $deployment_root" >&2
    return 1
  fi

  [ "$missing" -eq 0 ]
}

# The current magicPanel image owns online application image resolution and
# Compose orchestration. Its generated runtime must therefore expose the
# narrowly scoped Docker execution channel declared by the installer template.
# Rejecting stale materialization here prevents a newly refreshed image from
# starting against an older Compose file and failing later through the API.
validate_magicpanel_docker_runtime() {
  runtime_root=$1
  compose_file="$runtime_root/compose/magicPanel/docker-compose.yaml"

  [ -f "$compose_file" ] || {
    echo "magicPanel runtime compose is unavailable: $compose_file" >&2
    return 1
  }

  invalid=0
  for requirement in \
    'user: "${DEPLOYMENT_UID}:${DEPLOYMENT_GID}"' \
    '- "${DOCKER_GID}"' \
    '${WORKSPACE_ROOT_PATH}/apps/runtime/:/var/app/data/deployment-runtime/' \
    '${WORKSPACE_ROOT_PATH}/apps/config/:/var/app/application-runtime/config/' \
    '${WORKSPACE_ROOT_PATH}/apps/compose/:/var/app/application-runtime/compose/' \
    '${WORKSPACE_ROOT_PATH}/apps/data/:/var/app/application-runtime/data/' \
    '${WORKSPACE_ROOT_PATH}/apps/log/:/var/app/application-runtime/log/' \
    '${WORKSPACE_ROOT_PATH}/apps/temp/:/var/app/application-runtime/temp/' \
    '/var/run/docker.sock:/var/run/docker.sock' \
    'DOCKER_HOST: ${DOCKER_HOST:-unix:///var/run/docker.sock}' \
    'MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY: ${MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY:-pull}'; do
    if ! grep -F -- "$requirement" "$compose_file" >/dev/null 2>&1; then
      invalid=1
    fi
  done

  if ! grep -Eq "^[[:space:]]*container_name:[[:space:]]*['\"]?magicpanel['\"]?[[:space:]]*$" "$compose_file"; then
    invalid=1
  fi
  for app_lower_pair in magicFile:magicfile magicGateway:magicgateway magicWebPortal:magicwebportal; do
    app=${app_lower_pair%%:*}
    expected_container=${app_lower_pair#*:}
    app_compose="$runtime_root/compose/$app/docker-compose.yaml"
    if [ -f "$app_compose" ] && ! grep -Eq "^[[:space:]]*container_name:[[:space:]]*['\"]?${expected_container}['\"]?[[:space:]]*$" "$app_compose"; then
      invalid=1
    fi
  done

  if [ -f "$runtime_root/.env" ]; then
    for key in DEPLOYMENT_UID DEPLOYMENT_GID DOCKER_GID; do
      value=$(sed -n "s/^$key=//p" "$runtime_root/.env" | tail -n 1)
      case "$value" in
        ''|*[!0-9]*) invalid=1 ;;
      esac
    done
  fi

  if [ "$invalid" -ne 0 ]; then
    echo 'magicPanel runtime is stale: the Docker execution channel is not materialized' >&2
    echo 'component update cannot rebuild installation contracts; initialize matching deployment inputs' >&2
    echo 'preserve existing data and inspect the initialization failure; no automatic repair was attempted' >&2
    return 1
  fi
}
