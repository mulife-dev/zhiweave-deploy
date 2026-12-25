#!/bin/sh

# Shared image discovery/refresh helpers for deployment scripts. This file is
# sourced by initialize.sh, update.sh and release.sh; it intentionally has no
# side effects when loaded.

deployment_collect_compose_images() {
  image_output=$1
  env_file=$2
  compose_file=$3
  [ -f "$env_file" ] && [ -f "$compose_file" ] || return 0
  docker compose --env-file "$env_file" -f "$compose_file" config --images >> "$image_output"
}

deployment_collect_compose_directory_images() {
  image_output=$1
  env_file=$2
  directory=$3
  [ -f "$env_file" ] && [ -d "$directory" ] || return 0
  find "$directory" -name docker-compose.yaml -type f -print | sort | while IFS= read -r compose_file; do
    deployment_collect_compose_images "$image_output" "$env_file" "$compose_file"
  done
}

deployment_collect_application_runtime_images() {
  image_output=$1
  root=$2
  [ -d "$root/apps" ] || return 0
  if [ -d "$root/apps/config" ]; then
    find "$root/apps/config" -mindepth 4 -maxdepth 4 -name native-runtime.json -type f -print | sort | while IFS= read -r manifest; do
      jq -e '.components | type == "array" and length > 0 and all(.[]; .image | type == "string" and length > 0)' "$manifest" >/dev/null || exit 1
      jq -r '.components[].image' "$manifest" >> "$image_output" || exit 1
    done || return 1
  fi
  for runtime_root in "$root"/apps/runtime/*/*; do
    [ -d "$runtime_root" ] || continue
    namespace=$(basename "$(dirname "$runtime_root")")
    application_uuid=$(basename "$runtime_root")
    [ -z "$(find "$root/apps/config/$namespace/$application_uuid" -name native-runtime.json -type f -print -quit 2>/dev/null)" ] || continue
    deployment_collect_compose_directory_images "$image_output" "$runtime_root/.env" "$root/apps/compose/$namespace/$application_uuid"
  done
}

deployment_collect_release_images() {
  image_output=$1
  releases_root=$2
  deployments_root=$3
  [ -d "$releases_root" ] && [ -d "$deployments_root" ] || return 0
  for app_manifest in "$deployments_root"/*/app.json; do
    [ -f "$app_manifest" ] || continue
    release_app=$(jq -er '.releaseRef.application | select(type == "string" and length > 0)' "$app_manifest") || {
      echo "release application reference is invalid: $app_manifest" >&2
      return 1
    }
    release_version=$(jq -er '.releaseRef.version | select(type == "string" and length > 0)' "$app_manifest") || {
      echo "release version reference is invalid: $app_manifest" >&2
      return 1
    }
    case "$release_app" in
      */*|.|..) echo "release application reference is unsafe: $app_manifest" >&2; return 1 ;;
    esac
    case "$release_version" in
      */*|.|..) echo "release version reference is unsafe: $app_manifest" >&2; return 1 ;;
    esac
    image_file="$releases_root/$release_app/$release_version/image.json"
    [ -f "$image_file" ] && [ ! -L "$image_file" ] || {
      echo "release image manifest is unavailable: $image_file" >&2
      return 1
    }
    jq -er '(.reference | select(type == "string" and length > 0)) + ":" + (.tag | select(type == "string" and length > 0))' \
      "$image_file" >> "$image_output" || {
      echo "release image manifest is invalid: $image_file" >&2
      return 1
    }
  done
}

# Collect all images represented by the current deployment layout. When runtime
# environment files do not exist yet, fall back to services/.env.example and
# static release/deployment manifests so development pre-pull and preflight see
# the complete image inventory.
deployment_collect_image_references() {
  image_output=$1
  root=$2
  env_file=${3:-}
  core_env_file=${4:-}
  if [ -z "$env_file" ] || [ ! -f "$env_file" ]; then
    env_file="$root/services/.env.example"
  fi

  deployment_collect_compose_images "$image_output" "$env_file" "$root/services/compose/core/foundation/docker-compose.yaml"
  deployment_collect_compose_images "$image_output" "$env_file" "$root/services/compose/entry/docker-compose.yaml"
  deployment_collect_compose_directory_images "$image_output" "$env_file" "$root/services/compose/apm"
  deployment_collect_release_images "$image_output" "$root/services/platform/releases" "$root/services/platform/deployments"
  deployment_collect_release_images "$image_output" "$root/apps/releases" "$root/apps/deployments"
  if [ -n "$core_env_file" ]; then
    deployment_collect_compose_directory_images "$image_output" "$core_env_file" "$root/services/runtime/core/compose"
  fi
  deployment_collect_application_runtime_images "$image_output" "$root"

  # Compose excludes profile-only services and readiness probe helpers from
  # `config --images`; include both toolchain literals explicitly.
  printf '%s\n' docker.io/muidea/magicinstaller:master docker.io/alpine:3.22.0 >> "$image_output"
}

deployment_refresh_images() {
  image_output=$1
  policy=${MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY:-pull}
  case "$policy" in
    pull) ;;
    local)
      require_development_mode 'local image deployment' || return 1
      ;;
    *) echo 'MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY must be pull or local' >&2; return 1 ;;
  esac
  sort -u "$image_output" -o "$image_output"
  missing=0
  while IFS= read -r image; do
    [ -n "$image" ] || continue
    if [ "$policy" = local ]; then
      if docker image inspect "$image" >/dev/null 2>&1; then
        printf 'Using local image: %s\n' "$image"
      else
        printf 'local deployment image is unavailable: %s\n' "$image" >&2
        missing=1
      fi
      continue
    fi
    printf 'Refreshing image: %s\n' "$image"
    attempt=1
    max_attempts=5
    while ! docker pull "$image"; do
      if [ "$attempt" -ge "$max_attempts" ]; then
        printf 'image refresh failed after %s attempts: %s\n' "$max_attempts" "$image" >&2
        return 1
      fi
      delay=$((attempt * 2))
      attempt=$((attempt + 1))
      printf 'image refresh failed; retrying in %s seconds (%s/%s): %s\n' \
        "$delay" "$attempt" "$max_attempts" "$image" >&2
      sleep "$delay"
    done
  done < "$image_output"
  [ "$missing" -eq 0 ]
}
