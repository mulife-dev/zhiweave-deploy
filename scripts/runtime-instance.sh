#!/bin/sh

# Non-secret output from the Go deployment preflight, materialized before Base
# starts CAS/Panel. Base receives startup/initialization inputs only; its ORM
# assignment reader does not require an Installer-published CAS credential.

# Single-line secrets are non-whitespace printable ASCII, 16..4096 bytes. Do not
# trim an existing file: changing even a newline changes derived/shared secrets.
_deployment_validate_singleline_secret() (
  set -eu
  secret_file=$1
  label=$2
  [ -f "$secret_file" ] && [ ! -L "$secret_file" ] || {
    echo "$label is unavailable" >&2
    exit 1
  }
  [ "$(stat -c '%a' "$secret_file")" = 600 ] || {
    echo "$label permissions are unsafe" >&2
    exit 1
  }
  secret_size=$(stat -c '%s' "$secret_file")
  [ "$secret_size" -ge 16 ] && [ "$secret_size" -le 4096 ] || {
    echo "$label must contain 16..4096 bytes" >&2
    exit 1
  }
  secret_invalid=$(LC_ALL=C tr -d '\041-\176' < "$secret_file" | wc -c)
  [ "$secret_invalid" -eq 0 ] || {
    echo "$label must be single-line printable text without whitespace; existing keys were not changed" >&2
    exit 1
  }
)

deployment_validate_receipt_master() (
  set -eu
  _deployment_validate_singleline_secret "$1" 'foundation Base receipt master'
)

deployment_write_receipt_master() (
  set -eu
  umask 077
  receipt_master_file=$1
  if [ ! -e "$receipt_master_file" ] && [ ! -L "$receipt_master_file" ]; then
    # Command substitution removes OpenSSL's output newline. Persist the exact
    # bytes consumed by Go, never the newline-terminated command output.
    receipt_master_value=$(openssl rand -base64 36)
    (set -C; printf '%s' "$receipt_master_value" > "$receipt_master_file")
    unset receipt_master_value
  fi
  deployment_validate_receipt_master "$receipt_master_file"
)

# Check bind sources on the host before even starting the no-deps checker
# container: Docker must not create an absent Secret directory as root. The
# fixed foundation layout must agree with both .env and Compose overrides.
deployment_prepare_base_state() (
  set -eu
  umask 077
  deployment_root=$1
  for directory in "$deployment_root/services/data" "$deployment_root/services/data/base-runtime"; do
    [ ! -L "$directory" ] || { echo 'unsafe Base state directory' >&2; exit 1; }
    mkdir -p "$directory"
    [ -d "$directory" ] || exit 1
  done
  [ "$(stat -c '%a' "$deployment_root/services/data/base-runtime")" = 700 ] || {
    echo 'Base state directory must be owner-only' >&2
    exit 1
  }
  # Never clear or regenerate existing runtime history during initialization.
)

deployment_validate_base_mount_sources() (
  set -eu
  deployment_root=$1
  environment_file=$2
  expected_config="$deployment_root/services/runtime/foundation/config"
  expected_secret="$deployment_root/services/secret"
  for binding in "WORKSPACE_ROOT_PATH=$deployment_root" \
    "FOUNDATION_CONFIG_PATH=$expected_config" "SECRET_PATH=$expected_secret"; do
    key=${binding%%=*}
    expected=${binding#*=}
    actual=$(sed -n "s/^$key=//p" "$environment_file")
    [ "$actual" = "$expected" ] || {
      echo 'foundation Base mount environment differs from the deployment layout' >&2
      exit 1
    }
  done
  [ "${WORKSPACE_ROOT_PATH-$deployment_root}" = "$deployment_root" ] &&
    [ "${FOUNDATION_CONFIG_PATH-$expected_config}" = "$expected_config" ] &&
    [ "${SECRET_PATH-$expected_secret}" = "$expected_secret" ] || {
    echo 'foundation Base mount environment override is invalid' >&2
    exit 1
  }
  for directory in "$expected_config" "$expected_config/base" "$expected_secret" \
    "$deployment_root/services/data" "$deployment_root/services/data/base-runtime" \
    "$expected_secret/runtime" "$expected_secret/runtime/instances" \
    "$expected_secret/runtime/instances/platform-base" \
    "$expected_secret/runtime/instances/platform-base/initial-base"; do
    [ -d "$directory" ] && [ ! -L "$directory" ] || {
      echo 'foundation Base mount source is unavailable or unsafe' >&2
      exit 1
    }
  done
  settings_directory="$deployment_root/services/data/system-settings"
  [ ! -L "$settings_directory" ] && { [ ! -e "$settings_directory" ] || [ -d "$settings_directory" ]; } || {
    echo 'system settings mount source is unsafe' >&2
    exit 1
  }
  for directory in "$expected_secret/runtime" "$expected_secret/runtime/instances" \
    "$deployment_root/services/data/base-runtime" \
    "$expected_secret/runtime/instances/platform-base" \
    "$expected_secret/runtime/instances/platform-base/initial-base"; do
    [ "$(stat -c '%a' "$directory")" = 700 ] || {
      echo 'runtime instance directory must be owner-only' >&2
      exit 1
    }
  done
  receipt_key="$expected_secret/runtime/instances/platform-base/initial-base/runtime-receipt-key"
  [ -f "$receipt_key" ] && [ ! -L "$receipt_key" ] && [ "$(stat -c '%a' "$receipt_key")" = 600 ] || {
    echo 'foundation Base derived receipt key is unavailable or unsafe' >&2
    exit 1
  }

  # The canonical .env lines above are not a dotenv parser. Compose also
  # accepts export/whitespace/quoted declarations, interpolation and multiline
  # values. Verify the effective bind sources with the same Compose invocation
  # that starts the checker. `config` never creates containers or bind sources.
  # The full JSON may contain environment credentials: keep it in memory only,
  # suppress parser diagnostics, and emit neither values nor raw config on error.
  resolved=$(docker compose --profile installer --env-file "$environment_file" \
    -f "$deployment_root/services/compose/core/foundation/docker-compose.yaml" \
    config --format json 2>/dev/null) || {
    echo 'foundation Compose mount resolution failed' >&2
    exit 1
  }
  printf '%s\n' "$resolved" | jq -e --arg root "$deployment_root" \
    --arg config "$expected_config" --arg secret "$expected_secret" '
    def mounts:
      map({type, source: (.source | rtrimstr("/")),
        target: (.target | rtrimstr("/")), read_only: (.read_only // false)})
      | sort_by(.target);
    "/var/app/secret/runtime/security/5b915b5f2c8349c4ae3d2a25eb04d79a/bff-private-storage" as $panel |
    "/var/app/secret/runtime/instances/platform-base/initial-base/runtime-receipt-key" as $receipt |
    (.services.magicbase.volumes | mounts) == ([
      {type:"bind", source:"/etc/localtime", target:"/etc/localtime", read_only:true},
      {type:"bind", source:($config + "/base"), target:"/var/app/config", read_only:true},
      {type:"bind", source:($root + "/services/data/system-settings"), target:"/var/app/system-settings", read_only:true},
      {type:"bind", source:($root + "/services/data/base-runtime"), target:"/var/app/data/runtime-execution", read_only:false},
      {type:"bind", source:($secret + "/cas/private-storage-access-key"), target:"/var/app/secret/cas/private-storage-access-key", read_only:true},
      {type:"bind", source:($secret + ($panel | ltrimstr("/var/app/secret"))), target:$panel, read_only:true},
      {type:"bind", source:($secret + ($receipt | ltrimstr("/var/app/secret"))), target:"/var/app/secret/runtime-receipt-key", read_only:true},
      {type:"bind", source:($secret + "/runtime/instances/platform-base/initial-base"), target:"/var/app/secret/runtime-instance", read_only:true}
    ] | mounts) and
    (.services.magicinstaller.volumes | mounts) == ([
      {type:"bind", source:"/var/run/docker.sock", target:"/var/run/docker.sock", read_only:false},
      {type:"bind", source:$root, target:$root, read_only:false},
      {type:"bind", source:($secret + "/runtime"), target:"/var/app/secret/runtime", read_only:false}
    ] | mounts)' >/dev/null 2>&1 || {
    echo 'foundation effective Compose mounts differ from the startup contract' >&2
    exit 1
  }
)

# manifest_check is the caller's existing no-deps deployment-image entrypoint.
# All three lifecycle scripts use this read-only check before foundation up.
deployment_preflight_base_startup() (
  set -eu
  deployment_root=$1
  environment_file=$2
  manifest_deployment_root=${3:-"$deployment_root/services/runtime/platform/deployments"}
  deployment_validate_base_mount_sources "$deployment_root" "$environment_file"
  manifest_check --format=runtime-startup-check --instance=platform-base \
    --base-config="$deployment_root/services/runtime/foundation/config/base" \
    --base-source="$deployment_root/services/config/base" \
    --runtime-secret="$deployment_root/services/secret/runtime" \
    --foundation-compose="$deployment_root/services/compose/core/foundation/docker-compose.yaml" \
    "$deployment_root/services/platform/releases" "$manifest_deployment_root"
)

deployment_materialize_base_startup() (
  set -eu
  startup_json=$1
  base_config=$2
  runtime_secret=$3
  initialization_json=$4
  receipt_master_file=${5:-}
  umask 077

  # Reject invalid existing input before creating directories or deriving a
  # Base key. This must agree with the Go installer's receipt-key contract.
  if [ -n "$receipt_master_file" ]; then
    deployment_validate_receipt_master "$receipt_master_file"
  fi

  # This foundation Compose service is the initial default Base, not a generic
  # business-instance template. Changing its identity requires changing both
  # sides deliberately, never silently mounting another incarnation's secret.
  printf '%s\n' "$startup_json" | jq -e '
    .apiVersion == "magic.runtime-instance/v1" and
    .instanceId == "platform-base" and .incarnation == "initial-base" and
    .kind == "base" and .namespaceScope == "*" and
    .replicaId == "replica-1" and .replicaCount == 1 and
    .address == "http://magicbase:8080" and
    (.bootstrapApplications | length > 0)' >/dev/null || {
    echo 'foundation Base startup identity does not match its Compose owner' >&2
    exit 1
  }
  [ -d "$base_config" ] && [ ! -L "$base_config" ] || exit 1
  startup_digest="sha256:$(printf '%s' "$startup_json" | sha256sum | cut -d ' ' -f 1)"
  printf '%s\n' "$initialization_json" | jq -e --arg digest "$startup_digest" '
    .apiVersion == "magic.base-initialization/v1" and .startupDigest == $digest
    and (keys | sort) == ["apiVersion", "startupDigest"]' >/dev/null || {
    echo 'foundation Base initialization file does not match startup' >&2
    exit 1
  }
  for directory in "$runtime_secret" "$runtime_secret/instances" \
    "$runtime_secret/instances/platform-base" "$runtime_secret/instances/platform-base/initial-base"; do
    [ ! -L "$directory" ] || { echo 'unsafe runtime instance directory' >&2; exit 1; }
    mkdir -p "$directory"
    [ -d "$directory" ] && [ "$(stat -c '%a' "$directory")" = 700 ] || {
      echo 'runtime instance directory must be owner-only' >&2
      exit 1
    }
  done

  # The Panel keeps the deployment master under its application security
  # binding. Base receives only a startup-scoped derived key, so another
  # execution instance cannot forge observations for this incarnation even if
  # it learns the public startup digest. OpenSSL is used here because the host
  # already requires it for deployment secret generation. The OpenSSL process
  # receives the HMAC key as a private argument; never log this command.
  if [ -n "$receipt_master_file" ]; then
    master_hex=$(od -An -tx1 -v "$receipt_master_file" | tr -d ' \n')
    [ -n "$master_hex" ] || { echo 'foundation Base receipt master is empty' >&2; exit 1; }
    derived_key=$(printf 'magic.runtime-execution-receipt/key/v1\0%s' "$startup_digest" | \
      openssl dgst -sha256 -mac HMAC -macopt "hexkey:$master_hex" | awk '{print $NF}')
    case "$derived_key" in
      [0-9a-f][0-9a-f]*) [ "${#derived_key}" -eq 64 ] || exit 1 ;;
      *) echo 'foundation Base receipt key derivation failed' >&2; exit 1 ;;
    esac
    receipt_key="$runtime_secret/instances/platform-base/initial-base/runtime-receipt-key"
    if [ -e "$receipt_key" ]; then
      [ -f "$receipt_key" ] && [ ! -L "$receipt_key" ] && [ "$(stat -c '%a' "$receipt_key")" = 600 ] || {
        echo 'foundation Base receipt key is unsafe' >&2
        exit 1
      }
      [ "$(cat "$receipt_key")" = "$derived_key" ] || {
        echo 'foundation Base receipt key differs from startup identity' >&2
        exit 1
      }
    else
      temporary_key=$(mktemp "$runtime_secret/instances/platform-base/initial-base/.runtime-receipt-key.XXXXXX")
      trap 'rm -f "$temporary_key"' EXIT HUP INT TERM
      chmod 600 "$temporary_key"
      printf '%s' "$derived_key" > "$temporary_key"
      mv "$temporary_key" "$receipt_key"
      trap - EXIT HUP INT TERM
    fi
  fi

  temporary=$(mktemp -d "$base_config/.runtime-startup.XXXXXX")
  trap 'rm -rf "$temporary"' EXIT HUP INT TERM
  printf '%s\n' "$startup_json" | jq -r '.bootstrapApplications[]' | LC_ALL=C sort > "$temporary/declared"
  jq -er '.uuid' "$base_config"/bootstrap/*/app.json | LC_ALL=C sort > "$temporary/local"
  cmp "$temporary/declared" "$temporary/local" || {
    echo 'foundation Base startup differs from local bootstrap applications' >&2
    exit 1
  }
  printf '%s\n' "$startup_json" > "$temporary/runtime-instance.json"
  printf '%s\n' "$initialization_json" > "$temporary/initialization.json"
  [ ! -L "$base_config/runtime-instance.json" ] || exit 1
  [ ! -L "$base_config/initialization.json" ] || exit 1
  mv "$temporary/initialization.json" "$base_config/initialization.json"
  mv "$temporary/runtime-instance.json" "$base_config/runtime-instance.json"
)

deployment_materialize_entity_change_callback_token() (
  set -eu
  runtime_secret=$1
  umask 077

  for directory in "$runtime_secret" "$runtime_secret/instances" \
    "$runtime_secret/instances/platform-base" "$runtime_secret/instances/platform-base/initial-base" \
    "$runtime_secret/instances/platform-gateway" "$runtime_secret/instances/platform-gateway/initial-gateway"; do
    [ ! -L "$directory" ] || { echo 'unsafe runtime instance directory' >&2; exit 1; }
    mkdir -p "$directory" || exit 1
    [ -d "$directory" ] && [ "$(stat -c '%a' "$directory")" = 700 ] || {
      echo 'runtime instance directory must be owner-only' >&2
      exit 1
    }
  done

  base_token="$runtime_secret/instances/platform-base/initial-base/entity-change-callback-token"
  gateway_token="$runtime_secret/instances/platform-gateway/initial-gateway/entity-change-callback-token"

  [ ! -L "$base_token" ] && [ ! -L "$gateway_token" ] || {
    echo 'entity-change callback token path cannot be a symlink' >&2
    exit 1
  }

  _write_token_pair() (
    set -eu
    src_value=$1
    target=$2
    temp=$(mktemp "$(dirname "$target")/.entity-change-callback-token.XXXXXX") || exit 1
    trap 'rm -f "$temp"' EXIT HUP INT TERM
    chmod 600 "$temp" || exit 1
    printf '%s' "$src_value" > "$temp" || exit 1
    mv "$temp" "$target" || exit 1
    trap - EXIT HUP INT TERM
  )

  if [ -e "$base_token" ] && [ -e "$gateway_token" ]; then
    _deployment_validate_singleline_secret "$base_token" 'Base entity-change callback token' || exit 1
    _deployment_validate_singleline_secret "$gateway_token" 'Gateway entity-change callback token' || exit 1
    cmp -s "$base_token" "$gateway_token" || {
      echo 'Base and Gateway entity-change callback tokens differ; existing secrets were not changed' >&2
      exit 1
    }
  elif [ -e "$base_token" ]; then
    _deployment_validate_singleline_secret "$base_token" 'Base entity-change callback token' || exit 1
    _write_token_pair "$(cat "$base_token")" "$gateway_token" || exit 1
    _deployment_validate_singleline_secret "$gateway_token" 'Gateway entity-change callback token' || exit 1
  elif [ -e "$gateway_token" ]; then
    _deployment_validate_singleline_secret "$gateway_token" 'Gateway entity-change callback token' || exit 1
    _write_token_pair "$(cat "$gateway_token")" "$base_token" || exit 1
    _deployment_validate_singleline_secret "$base_token" 'Base entity-change callback token' || exit 1
  else
    token_value=$(openssl rand -base64 36) || exit 1
    _write_token_pair "$token_value" "$base_token" || exit 1
    _write_token_pair "$token_value" "$gateway_token" || exit 1
    unset token_value
    _deployment_validate_singleline_secret "$base_token" 'Base entity-change callback token' || exit 1
    _deployment_validate_singleline_secret "$gateway_token" 'Gateway entity-change callback token' || exit 1
  fi
)
