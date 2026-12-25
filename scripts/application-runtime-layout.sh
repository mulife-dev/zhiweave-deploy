#!/bin/sh

# Iterate only complete Compose declarations in the functional application tree.
application_runtime_compose_files() {
  root=$1
  [ -d "$root/apps/compose" ] || return 0
  find "$root/apps/compose" -mindepth 4 -maxdepth 4 -type f -name docker-compose.yaml -print | sort
}

application_runtime_root_for_compose() {
  root=$1 compose_file=$2
  application_uuid=$(basename "$(dirname "$(dirname "$compose_file")")")
  namespace=$(basename "$(dirname "$(dirname "$(dirname "$compose_file")")")")
  printf '%s/apps/runtime/%s/%s\n' "$root" "$namespace" "$application_uuid"
}

application_runtime_is_native() {
  root=$1 compose_file=$2
  application=$(basename "$(dirname "$compose_file")")
  application_uuid=$(basename "$(dirname "$(dirname "$compose_file")")")
  namespace=$(basename "$(dirname "$(dirname "$(dirname "$compose_file")")")")
  [ -f "$root/apps/config/$namespace/$application_uuid/$application/native-runtime.json" ]
}
