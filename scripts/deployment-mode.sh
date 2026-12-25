#!/bin/sh

# Deployment mode is process-scoped. It is deliberately never written to
# services/.env or generated runtime files.
deployment_mode() {
  case "${MAGIC_DEPLOYMENT_MODE:-}" in
    development) printf '%s\n' development ;;
    '') printf '%s\n' release ;;
    *)
      printf 'warning: MAGIC_DEPLOYMENT_MODE has an unsupported value; enforcing release mode\n' >&2
      printf '%s\n' release
      ;;
  esac
}

deployment_is_development() {
  [ "$(deployment_mode)" = development ]
}

deployment_validate_image_resolution_policy() {
  case "${MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY:-pull}" in
    pull) ;;
    local) require_development_mode 'local image deployment' ;;
    *) echo 'MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY must be pull or local' >&2; return 1 ;;
  esac
}

# Initialization/reset consume prepared images; update alone refreshes registry tags.
# The setting is process-scoped and is inherited by Compose and installer children.
deployment_set_lifecycle_image_policy() {
  case "$1" in
    initialize|reset)
      if deployment_is_development; then
        MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY=local
        export MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY
      fi
      ;;
    update)
      require_development_mode update.sh || return 1
      MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY=pull
      export MAGIC_DEPLOYMENT_IMAGE_RESOLVE_POLICY
      ;;
    *) echo 'unknown image lifecycle operation' >&2; return 1 ;;
  esac
  deployment_validate_image_resolution_policy
}

require_development_mode() {
  operation=$1
  if ! deployment_is_development; then
    echo "$operation is restricted to explicit development mode; set MAGIC_DEPLOYMENT_MODE=development" >&2
    return 1
  fi
}

deployment_validate_image_lock() {
  root=$1
  lock_file=${2:-$root/services/images.lock.json}
  [ -f "$lock_file" ] || {
    echo "release image lock is unavailable: $lock_file" >&2
    echo 'source checkout: rerun with MAGIC_DEPLOYMENT_MODE=development' >&2
    echo 'release package: restore the lock file and run ./load.sh before initialization' >&2
    return 1
  }
  docker run --pull=never --rm --entrypoint /var/app/deployment-image-lock-check \
    --volume /var/run/docker.sock:/var/run/docker.sock \
    --volume "$root/services:/var/app/services:ro" \
    docker.io/muidea/magicinstaller:master \
    /var/app/services/images.lock.json >/dev/null
}
