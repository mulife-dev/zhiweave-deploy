#!/bin/sh

deployment_validate_domain() {
  domain=$1

  [ -n "$domain" ] && [ "${#domain}" -le 253 ] || {
    echo "invalid deployment domain: $domain" >&2
    return 1
  }
  printf '%s\n' "$domain" | grep -Eq '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)*[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$' || {
    echo "invalid deployment domain: $domain" >&2
    echo 'use a base domain without a scheme, port, path, or wildcard' >&2
    return 1
  }
}

deployment_render_platform_inputs() {
  source_deployment_root=$1
  runtime_deployment_root=$2
  source_config_root=$3
  runtime_config_root=$4
  domain=$5

  [ -d "$source_deployment_root" ] || {
    echo "platform deployment declarations are unavailable: $source_deployment_root" >&2
    return 1
  }

  rm -rf "$runtime_deployment_root" "$runtime_config_root"
  mkdir -p "$runtime_deployment_root" "$runtime_config_root/traefik/dynamic"
  cp -R "$source_deployment_root/." "$runtime_deployment_root/"

  source_route="$source_config_root/traefik/dynamic/apm.toml"
  [ -f "$source_route" ] || {
    echo "Traefik route template is unavailable: $source_route" >&2
    return 1
  }
  cp "$source_route" "$runtime_config_root/traefik/dynamic/apm.toml"

  find "$runtime_deployment_root" -type f -name '*.json' -exec sed -i "s/local\\.vpc/$domain/g" {} +
  find "$runtime_config_root/traefik/dynamic" -type f -name '*.toml' -exec sed -i "s/local\\.vpc/$domain/g" {} +
}
