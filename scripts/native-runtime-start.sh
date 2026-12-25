#!/bin/sh

# Resume only containers recorded by platform stop, not every exited workload.
start_native_application_runtimes() (
  runtime_env=$1 journal=$2
  [ -f "$journal" ] || return 0
  network=$(sed -n 's/^APPS_NETWORK=//p' "$runtime_env" | tail -n 1)
  [ -n "$network" ] || { echo 'native runtime network is unavailable' >&2; exit 1; }
  temporary=$(mktemp -d)
  trap 'rm -rf "$temporary"' EXIT HUP INT TERM
  jq -e --arg network "$network" '
    type == "array" and all(.[];
      (.id | test("^[0-9a-f]{64}$")) and (.network == $network or .network == (.project + "-internal")) and
      (.project | test("^native-[0-9a-f]{12}$"))) and
    (length == (unique_by(.id) | length))
  ' "$journal" >/dev/null || { echo 'native resume record is invalid' >&2; exit 1; }
  jq -r '.[].id' "$journal" > "$temporary/ids" || exit 1
  # Validate the entire set before starting any recorded container. Changed or
  # deleted containers require deployment recovery, not name-based recreation.
  while IFS= read -r container; do
    [ -n "$container" ] || continue
    docker inspect "$container" > "$temporary/inspect" || exit 1
    entry_network=$(jq -r --arg id "$container" 'map(select(.id == $id))[0].network' "$journal") || exit 1
    native_container_resume_record "$temporary/inspect" "$entry_network" > "$temporary/current" || exit 1
    jq -e --arg id "$container" --slurpfile current "$temporary/current" \
      'map(select(.id == $id)) == $current' "$journal" >/dev/null || {
      echo "native resume identity changed: $container" >&2; exit 1;
    }
  done < "$temporary/ids"
  while IFS= read -r container; do
    [ -n "$container" ] || continue
    docker start "$container" || exit 1
  done < "$temporary/ids"
  # Start the complete set so components can reconnect to one another, then
  # wait for Docker healthchecks (where declared) before opening the ingress.
  elapsed=0
  while :; do
    pending=false
    while IFS= read -r container; do
      [ -n "$container" ] || continue
      docker inspect "$container" > "$temporary/inspect" || exit 1
      if ! jq -e '.[0].State | .Running == true and .Restarting == false and
          ((.Health == null) or .Health.Status == "healthy")' "$temporary/inspect" >/dev/null; then
        pending=true
      fi
    done < "$temporary/ids"
    [ "$pending" = true ] || break
    [ "$elapsed" -lt 120 ] || { echo 'native runtime readiness timed out; resume record retained' >&2; exit 1; }
    sleep 2
    elapsed=$((elapsed + 2))
  done
  rm "$journal"
)
