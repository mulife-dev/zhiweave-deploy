#!/bin/sh

# Materializes every platform-owned dynamic route beside generated ingress
# routes. Traefik's file provider watches one flat directory and does not
# discover files below a nested runtime directory.

deployment_materialize_traefik_route() {
  traefik_source_file=$1
  traefik_target_file=$2
  [ -f "$traefik_source_file" ] || { echo "Traefik dynamic route is unavailable: $traefik_source_file" >&2; return 1; }
  traefik_temporary_file="$traefik_target_file.tmp.$$"
  if ! cp "$traefik_source_file" "$traefik_temporary_file" || ! chmod 644 "$traefik_temporary_file" || ! mv -f "$traefik_temporary_file" "$traefik_target_file"; then
    rm -f "$traefik_temporary_file"
    return 1
  fi
}

deployment_materialize_traefik_dynamic() {
  traefik_static_dynamic_root=$1
  traefik_platform_dynamic_root=$2
  traefik_runtime_dynamic_root=$3
  traefik_tls_root=${4:-}
  traefik_domain=${5:-local.vpc}
  mkdir -p "$traefik_runtime_dynamic_root"
  traefik_static_root=$(dirname "$traefik_runtime_dynamic_root")/ingress
  mkdir -p "$traefik_static_root"
  traefik_static_temporary="$traefik_static_root/traefik.toml.tmp.$$"
  cp "$(dirname "$traefik_static_dynamic_root")/traefik.toml" "$traefik_static_temporary"
  if [ -n "$traefik_tls_root" ] && [ -f "$traefik_tls_root/traefik-acme.toml" ]; then
    printf '\n' >> "$traefik_static_temporary"
    cat "$traefik_tls_root/traefik-acme.toml" >> "$traefik_static_temporary"
    rm -f "$traefik_runtime_dynamic_root/tls.toml"
  else
    # Keep [entryPoints.https.http.tls] in file-certificate mode as well so
    # HTTPS routers omitting a router-level .tls block still enforce TLS.
    printf '\n[entryPoints.https.http.tls]\n' >> "$traefik_static_temporary"
    deployment_materialize_traefik_route "$traefik_static_dynamic_root/tls.toml" "$traefik_runtime_dynamic_root/tls.toml"
  fi
  chmod 644 "$traefik_static_temporary"
  mv -f "$traefik_static_temporary" "$traefik_static_root/traefik.toml"
  deployment_materialize_traefik_route "$traefik_static_dynamic_root/gateway.toml" "$traefik_runtime_dynamic_root/gateway.toml"
  deployment_materialize_traefik_route "$traefik_static_dynamic_root/cas.toml" "$traefik_runtime_dynamic_root/cas.toml"
  # The caller supplies the validated deployment domain. Ordinary start never
  # calls this materializer or changes prepared routing.
  traefik_temporary_file="$traefik_runtime_dynamic_root/global.toml.tmp.$$"
  sed "s/local\\.vpc/$traefik_domain/g" "$traefik_static_dynamic_root/global.toml" > "$traefik_temporary_file" || return 1
  chmod 644 "$traefik_temporary_file" && mv -f "$traefik_temporary_file" "$traefik_runtime_dynamic_root/global.toml" || return 1
  deployment_materialize_traefik_route "$traefik_platform_dynamic_root/apm.toml" "$traefik_runtime_dynamic_root/apm.toml"

}

# Ordinary startup must not rewrite routing or repair old generated files.
deployment_validate_traefik_runtime() (
  set -eu
  runtime_root=$1 tls_root=$2
  for file in "$runtime_root/ingress/traefik.toml" \
    "$runtime_root/traefik/gateway.toml" "$runtime_root/traefik/cas.toml" \
    "$runtime_root/traefik/global.toml" "$runtime_root/traefik/apm.toml"; do
    [ -f "$file" ] && [ ! -L "$file" ] || {
      echo 'prepared Traefik runtime is missing or redirected; initialize matching deployment inputs' >&2
      exit 1
    }
  done
  grep -Eq '^[[:space:]]*\[entryPoints\.https\.http\.tls\][[:space:]]*$' "$runtime_root/ingress/traefik.toml" || {
    echo 'prepared Traefik static entrypoint TLS block is missing; re-initialize with current deployment inputs' >&2
    exit 1
  }
  if [ ! -f "$tls_root/traefik-acme.toml" ]; then
    [ -f "$runtime_root/traefik/tls.toml" ] && [ ! -L "$runtime_root/traefik/tls.toml" ] || {
      echo 'prepared Traefik TLS runtime is unavailable' >&2; exit 1;
    }
  fi
)
