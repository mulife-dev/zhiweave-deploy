#!/bin/sh

# Native Compose files use Panel-container paths and may be unreadable from the
# host. Identify live containers through Docker's Compose labels instead.
stop_native_application_runtimes() (
  runtime_env=$1
  action=${3:-stop}
  case "$action" in stop|remove) ;; *) echo "invalid native lifecycle action" >&2; exit 1 ;; esac
  journal=${2:-"$(dirname "$runtime_env")/native-resume.json"}
  [ -f "$runtime_env" ] || return 0
  network=$(sed -n 's/^APPS_NETWORK=//p' "$runtime_env" | tail -n 1)
  case "$network" in
    ''|*[!a-zA-Z0-9_.-]*) echo 'native runtime network is unavailable or invalid' >&2; exit 1 ;;
  esac
  temporary=$(mktemp -d)
  trap 'rm -rf "$temporary"' EXIT HUP INT TERM
  if [ "$action" = remove ]; then set -- -a; else set --; fi
  docker ps "$@" -q --filter "network=$network" --filter label=com.docker.compose.project > "$temporary/candidates" || exit 1
  : > "$temporary/owned"
  : > "$temporary/records"
  : > "$temporary/seen_ids"
  : > "$temporary/projects"
  while IFS= read -r container; do
    [ -n "$container" ] || continue
    docker inspect "$container" > "$temporary/inspect" || exit 1
    project=$(jq -er '.[0].Config.Labels["com.docker.compose.project"]' "$temporary/inspect") || exit 1
    printf '%s\n' "$project" | grep -Eq '^native-[0-9a-f]{12}$' || continue
    # The path carries the namespace/application identity used by Runner's
    # NativeRuntimeProjectName; a native-like name alone grants no ownership.
    jq -er --arg network "$network" --arg project "$project" --arg action "$action" '
      .[0] as $c | $c.Config.Labels as $l |
      ($l["com.docker.compose.project.config_files"] as $compose |
        if $action == "remove" and ($compose | test("^/var/app/data/deployment-runtime/")) then
          $compose | capture("^/var/app/data/deployment-runtime/(?<namespace>[A-Za-z0-9_-]+)/(?<app>[A-Za-z0-9_-]+)/compose/[A-Za-z0-9_-]+/docker-compose\\.yaml$")
        else
          $compose | capture("^/var/app/application-runtime/compose/(?<namespace>[A-Za-z0-9_-]+)/(?<app>[A-Za-z0-9_-]+)/[A-Za-z0-9_-]+/docker-compose\\.yaml$")
        end) as $identity |
      select($c.NetworkSettings.Networks[$network] != null) |
      select($l["com.docker.compose.project.working_dir"] == ($l["com.docker.compose.project.config_files"] | sub("/docker-compose\\.yaml$"; ""))) |
      select($l["com.docker.compose.service"] | test("^[a-z0-9][a-z0-9_-]*$")) |
      select(
        (($l["com.docker.compose.service"] | startswith($project + "-")) and
        $c.Name == ("/" + $l["com.docker.compose.service"])) or
        ((($l["com.docker.compose.service"] | startswith($project + "-")) | not) and
        $c.Name == ("/" + $project + "-" + $l["com.docker.compose.service"]))
      ) |
      select(($l["io.platform.deployment-id"] // $identity.app) == $identity.app) |
      [$c.Id, $identity.namespace, ($l["io.platform.runtime.application-uuid"] // $identity.app)] | @tsv
    ' "$temporary/inspect" > "$temporary/identity" || {
      echo "native runtime ownership could not be verified: $container" >&2; exit 1;
    }
    container_id=$(cut -f 1 "$temporary/identity")
    namespace=$(cut -f 2 "$temporary/identity")
    application=$(cut -f 3 "$temporary/identity")
    expected="native-$(printf '%s\000%s' "$namespace" "$application" | sha256sum | cut -c 1-12)"
    [ "$project" = "$expected" ] || { echo "native runtime project identity mismatch: $container" >&2; exit 1; }
    printf '%s\n' "$container_id" >> "$temporary/seen_ids"
    printf '%s\n' "$project" >> "$temporary/projects"
    printf '%s\n' "$container" >> "$temporary/owned"
    native_container_resume_record "$temporary/inspect" "$network" >> "$temporary/records" || exit 1
  done < "$temporary/candidates"
  # Pass 2: discover isolated appInternal containers attached strictly to each
  # owned project's per-app internal network (<project>-internal).
  sort -u "$temporary/projects" > "$temporary/unique_projects"
  while IFS= read -r project; do
    [ -n "$project" ] || continue
    internal="${project}-internal"
    docker ps "$@" -q --filter "label=com.docker.compose.project=$project" > "$temporary/project_candidates" || exit 1
    while IFS= read -r container; do
      [ -n "$container" ] || continue
      docker inspect "$container" > "$temporary/inspect" || exit 1
      container_id=$(jq -er '.[0].Id' "$temporary/inspect") || exit 1
      if grep -Fxq "$container_id" "$temporary/seen_ids"; then
        continue
      fi
      jq -er --arg internal "$internal" --arg project "$project" --arg action "$action" '
        .[0] as $c | $c.Config.Labels as $l |
        ($l["com.docker.compose.project.config_files"] as $compose |
          if $action == "remove" and ($compose | test("^/var/app/data/deployment-runtime/")) then
            $compose | capture("^/var/app/data/deployment-runtime/(?<namespace>[A-Za-z0-9_-]+)/(?<app>[A-Za-z0-9_-]+)/compose/[A-Za-z0-9_-]+/docker-compose\\.yaml$")
          else
            $compose | capture("^/var/app/application-runtime/compose/(?<namespace>[A-Za-z0-9_-]+)/(?<app>[A-Za-z0-9_-]+)/[A-Za-z0-9_-]+/docker-compose\\.yaml$")
          end) as $identity |
        select($c.NetworkSettings.Networks[$internal] != null and ($c.NetworkSettings.Networks | keys == [$internal])) |
        select($l["com.docker.compose.project.working_dir"] == ($l["com.docker.compose.project.config_files"] | sub("/docker-compose\\.yaml$"; ""))) |
        select($l["com.docker.compose.service"] | test("^[a-z0-9][a-z0-9_-]*$")) |
        select(
          (($l["com.docker.compose.service"] | startswith($project + "-")) and
          $c.Name == ("/" + $l["com.docker.compose.service"])) or
          ((($l["com.docker.compose.service"] | startswith($project + "-")) | not) and
          $c.Name == ("/" + $project + "-" + $l["com.docker.compose.service"]))
        ) |
        select(($l["io.platform.deployment-id"] // $identity.app) == $identity.app) |
        [$identity.namespace, ($l["io.platform.runtime.application-uuid"] // $identity.app)] | @tsv
      ' "$temporary/inspect" > "$temporary/identity" || {
        echo "isolated native runtime ownership could not be verified: $container" >&2; exit 1;
      }
      namespace=$(cut -f 1 "$temporary/identity")
      application=$(cut -f 2 "$temporary/identity")
      expected="native-$(printf '%s\000%s' "$namespace" "$application" | sha256sum | cut -c 1-12)"
      [ "$project" = "$expected" ] || { echo "native runtime project identity mismatch: $container" >&2; exit 1; }
      printf '%s\n' "$container_id" >> "$temporary/seen_ids"
      printf '%s\n' "$container" >> "$temporary/owned"
      native_container_resume_record "$temporary/inspect" "$internal" >> "$temporary/records" || exit 1
    done < "$temporary/project_candidates"
  done < "$temporary/unique_projects"
  if [ "$action" = remove ]; then
    while IFS= read -r container; do
      [ -n "$container" ] || continue
      docker rm -f "$container" || exit 1
    done < "$temporary/owned"
    while IFS= read -r project; do
      [ -n "$project" ] || continue
      internal="${project}-internal"
      if ! net_labels=$(docker network inspect --format '{{json .Labels}}' "$internal" 2>"$temporary/net_err"); then
        if grep -Eqi 'no such network|not found' "$temporary/net_err"; then
          continue
        fi
        cat "$temporary/net_err" >&2
        exit 1
      fi
      printf '%s\n' "$net_labels" | jq -e --arg project "$project" '.["com.docker.compose.project"] == $project' >/dev/null || {
        echo "native internal network ownership mismatch: $internal" >&2; exit 1;
      }
      docker network rm "$internal" || exit 1
    done < "$temporary/unique_projects"
    return 0
  fi
  # Persist before stopping: interruption must not lose already stopped IDs.
  [ -f "$journal" ] || printf '[]\n' > "$temporary/previous"
  previous="$temporary/previous"
  if [ -f "$journal" ]; then previous="$journal"; fi
  jq -e 'type == "array"' "$previous" >/dev/null || exit 1
  (umask 077; jq -s --slurpfile old "$previous" '$old[0] + . | unique_by(.id)' "$temporary/records" > "$journal.pending") || exit 1
  mv "$journal.pending" "$journal" || exit 1
  while IFS= read -r container; do
    [ -n "$container" ] || continue
    docker stop "$container" || exit 1
  done < "$temporary/owned"
)

# Store only immutable container identity and Compose ownership, never Env.
native_container_resume_record() {
  jq -ce --arg network "$2" '.[0] |
    select(.NetworkSettings.Networks[$network] != null) |
    {id:.Id, name:.Name, image:.Image, network:$network,
     project:.Config.Labels["com.docker.compose.project"],
     service:.Config.Labels["com.docker.compose.service"],
     compose:.Config.Labels["com.docker.compose.project.config_files"]} |
    select(all(.[]; type == "string" and length > 0))' "$1"
}
