#!/bin/sh

# Read-only runtime container and HTTPS health check for an initialized magicPlatform deployment.
set -eu
export PYTHONDONTWRITEBYTECODE=1

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DEFAULT_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

. "$SCRIPT_DIR/deployment-oem.sh"

usage() {
  cat <<'EOF'
Usage: deployment-health.sh [options]

Options:
  --root <dir>             magicPlatform root (default: script parent)
  --domain <fqdn>          target base domain override
  --base-url <url>         panel base HTTPS URL (default: https://panel.<domain>)
  --apm-url <url>          APM base HTTPS URL override (used with --include-apm)
  --target-address <addr>  explicit IP/host override passed to curl --resolve
  --ca-file <path>         explicit CA / leaf certificate file for curl
  --system-ca              use system trust store even if local deployment certs exist
  --insecure               allow unverified TLS (only when explicitly requested)
  --include-apm            also verify optional APM containers and HTTPS endpoints
  --skip-docker            skip Docker container checks (for remote verification)
  --skip-http              skip HTTPS endpoint checks
  --timeout <sec>          curl request timeout seconds (default: 5)
  --json                   emit machine-readable JSON summary
  -h, --help               show this help message
EOF
}

ROOT="$DEFAULT_ROOT"
DOMAIN_OVERRIDE=""
DOMAIN_EXPLICIT=0
BASE_URL=""
BASE_URL_EXPLICIT=0
APM_URL=""
APM_URL_EXPLICIT=0
TARGET_ADDRESS=""
CA_FILE=""
SYSTEM_CA=0
INSECURE=0
INCLUDE_APM=0
SKIP_DOCKER=0
SKIP_HTTP=0
TIMEOUT=5
JSON_OUTPUT=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root)
      [ "$#" -ge 2 ] || { echo "missing value for --root" >&2; exit 2; }
      ROOT=$(CDPATH= cd -- "$2" && pwd)
      shift 2
      ;;
    --domain)
      [ "$#" -ge 2 ] || { echo "missing value for --domain" >&2; exit 2; }
      DOMAIN_OVERRIDE=$2
      DOMAIN_EXPLICIT=1
      shift 2
      ;;
    --base-url)
      [ "$#" -ge 2 ] || { echo "missing value for --base-url" >&2; exit 2; }
      BASE_URL=${2%/}
      BASE_URL_EXPLICIT=1
      shift 2
      ;;
    --apm-url)
      [ "$#" -ge 2 ] || { echo "missing value for --apm-url" >&2; exit 2; }
      APM_URL=${2%/}
      APM_URL_EXPLICIT=1
      shift 2
      ;;
    --target-address)
      [ "$#" -ge 2 ] || { echo "missing value for --target-address" >&2; exit 2; }
      TARGET_ADDRESS=$2
      shift 2
      ;;
    --ca-file)
      [ "$#" -ge 2 ] || { echo "missing value for --ca-file" >&2; exit 2; }
      CA_FILE=$2
      shift 2
      ;;
    --system-ca)
      SYSTEM_CA=1
      shift
      ;;
    --insecure)
      INSECURE=1
      shift
      ;;
    --include-apm)
      INCLUDE_APM=1
      shift
      ;;
    --skip-docker)
      SKIP_DOCKER=1
      shift
      ;;
    --skip-http)
      SKIP_HTTP=1
      shift
      ;;
    --timeout)
      [ "$#" -ge 2 ] || { echo "missing value for --timeout" >&2; exit 2; }
      TIMEOUT=$2
      shift 2
      ;;
    --json)
      JSON_OUTPUT=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "$TIMEOUT" in
  ''|*[!0-9]*) echo "--timeout must be a positive integer" >&2; exit 2 ;;
esac
[ "$TIMEOUT" -gt 0 ] || { echo "--timeout must be > 0" >&2; exit 2; }

CHECKS_FILE=$(mktemp)
trap 'rm -f "$CHECKS_FILE"' EXIT HUP INT TERM

FAIL_COUNT=0

record_check() {
  status=$1
  name=$2
  detail=$3
  printf '%s\t%s\t%s\n' "$status" "$name" "$detail" >> "$CHECKS_FILE"
  if [ "$status" = "FAIL" ]; then
    FAIL_COUNT=$((FAIL_COUNT + 1))
  fi
  if [ "$JSON_OUTPUT" -eq 0 ]; then
    printf '[%s] %s: %s\n' "$status" "$name" "$detail"
  fi
}

env_value() {
  key=$1
  file=$2
  [ -f "$file" ] || return 0
  sed -n "s/^$key=//p" "$file" | tail -n 1
}

ENV_FILE="$ROOT/services/.env"
ENV_DOMAIN=""
if [ -f "$ENV_FILE" ]; then
  ENV_DOMAIN=$(env_value DOMAIN_NAME "$ENV_FILE")
fi
RESOLVED_DOMAIN="$DOMAIN_OVERRIDE"
if [ -z "$RESOLVED_DOMAIN" ] && [ -n "$ENV_DOMAIN" ]; then
  RESOLVED_DOMAIN="$ENV_DOMAIN"
fi
if [ -z "$RESOLVED_DOMAIN" ] && [ -f "$ROOT/services/runtime/oem/oem.json" ]; then
  RESOLVED_DOMAIN=$(deployment_oem_domain "$ROOT/services/runtime/oem/oem.json" 2>/dev/null || true)
fi
if [ -z "$RESOLVED_DOMAIN" ] && [ -f "$ROOT/services/oem/oem.json" ]; then
  RESOLVED_DOMAIN=$(deployment_oem_domain "$ROOT/services/oem/oem.json" 2>/dev/null || true)
fi
if [ -z "$RESOLVED_DOMAIN" ] && [ -f "$ROOT/services/.env.example" ]; then
  RESOLVED_DOMAIN=$(env_value DOMAIN_NAME "$ROOT/services/.env.example")
fi

if [ -z "$BASE_URL" ] && [ -n "$RESOLVED_DOMAIN" ]; then
  BASE_URL="https://panel.$RESOLVED_DOMAIN"
fi
if [ "$INCLUDE_APM" -eq 1 ] && [ -z "$APM_URL" ]; then
  case "$BASE_URL" in
    https://panel.*)
      APM_URL="https://apm.${BASE_URL#https://panel.}"
      ;;
    *)
      if [ -n "$RESOLVED_DOMAIN" ]; then
        APM_URL="https://apm.$RESOLVED_DOMAIN"
      fi
      ;;
  esac
fi

inspect_container() {
  cname=$1
  label=$2
  line=$(docker inspect --format '{{.State.Running}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.Status}}' "$cname" 2>/dev/null || true)
  if [ -z "$line" ]; then
    record_check FAIL "container:$label" "container '$cname' not found"
    return 0
  fi
  running=${line%%|*}
  rest=${line#*|}
  health=${rest%%|*}
  status=${rest#*|}
  if [ "$running" = "true" ] && [ "$health" != "unhealthy" ]; then
    record_check PASS "container:$label" "container=$cname status=$status health=$health"
  else
    record_check FAIL "container:$label" "container=$cname status=$status health=$health"
  fi
}

compose_containers_from_yaml() {
  yaml_file=$1
  [ -f "$yaml_file" ] || return 0
  sed -n -E "s/^[[:space:]]*container_name:[[:space:]]*['\"]?([A-Za-z0-9_.-]+)['\"]?[[:space:]]*$/\1/p" "$yaml_file"
}

if [ "$SKIP_DOCKER" -eq 0 ]; then
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    record_check FAIL "docker_daemon" "docker daemon unavailable"
  else
    record_check PASS "docker_daemon" "docker daemon reachable"
    for cname in postgres magicbase magiccas traefik; do
      inspect_container "$cname" "$cname"
    done

    CORE_COMPOSE_ROOT="$ROOT/services/runtime/core/compose"
    for app in magicFile magicPanel magicGateway magicWebPortal; do
      compose_file="$CORE_COMPOSE_ROOT/$app/docker-compose.yaml"
      if [ ! -f "$compose_file" ]; then
        record_check FAIL "compose:$app" "missing core runtime compose: $compose_file"
        continue
      fi
      cnames=$(compose_containers_from_yaml "$compose_file")
      if [ -z "$cnames" ]; then
        inspect_container "$(printf '%s' "$app" | tr '[:upper:]' '[:lower:]')" "$app"
      else
        for cname in $cnames; do
          inspect_container "$cname" "$app"
        done
      fi
    done

    if [ "$INCLUDE_APM" -eq 1 ]; then
      for cname in node-exporter cadvisor postgres-exporter prometheus grafana; do
        inspect_container "$cname" "apm:$cname"
      done
    fi

    if [ -d "$ROOT/apps/compose" ]; then
      find "$ROOT/apps/compose" -name docker-compose.yaml -type f | sort | while IFS= read -r app_compose; do
        app_cnames=$(compose_containers_from_yaml "$app_compose")
        for cname in $app_cnames; do
          line=$(docker inspect --format '{{.State.Running}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.Status}}' "$cname" 2>/dev/null || true)
          if [ -z "$line" ] || [ "${line%%|*}" != "true" ]; then
            printf 'FAIL\tapp:%s\tcontainer=%s state=%s\n' "$cname" "$cname" "${line:-missing}" >> "$CHECKS_FILE"
          else
            printf 'PASS\tapp:%s\tcontainer=%s state=%s\n' "$cname" "$cname" "$line" >> "$CHECKS_FILE"
          fi
        done
      done
      # Recount FAIL lines written inside subshell pipeline.
      FAIL_COUNT=$(grep -c '^FAIL	' "$CHECKS_FILE" || true)
      if [ "$JSON_OUTPUT" -eq 0 ] && [ -d "$ROOT/apps/compose" ]; then
        grep '	app:' "$CHECKS_FILE" | while IFS='	' read -r st nm dt; do
          printf '[%s] %s: %s\n' "$st" "$nm" "$dt"
        done || true
      fi
    fi
  fi
else
  record_check SKIP "docker_daemon" "skipped by --skip-docker"
fi

if [ "$SKIP_HTTP" -eq 0 ]; then
  if [ -z "$BASE_URL" ]; then
    record_check FAIL "https_base_url" "unable to resolve --base-url or domain"
  elif ! command -v curl >/dev/null 2>&1; then
    record_check FAIL "http_client" "curl is required for HTTPS health checks"
  else
    tls_mode="system-ca"
    CURL_CA_OPT=""
    if [ -n "$CA_FILE" ]; then
      if [ -r "$CA_FILE" ]; then
        CURL_CA_OPT="$CA_FILE"
        tls_mode="custom-ca:$CA_FILE"
      else
        record_check FAIL "http_ca_file" "unreadable CA file: $CA_FILE"
      fi
    elif [ "$INSECURE" -eq 1 ]; then
      tls_mode="insecure"
    elif [ "$SYSTEM_CA" -eq 0 ] && [ "$SKIP_DOCKER" -eq 0 ] && [ "$BASE_URL_EXPLICIT" -eq 0 ] && { [ "$DOMAIN_EXPLICIT" -eq 0 ] || { [ -n "$ENV_DOMAIN" ] && [ "$DOMAIN_OVERRIDE" = "$ENV_DOMAIN" ]; }; }; then
      if [ -r "$ROOT/services/secret/tls/ca.crt" ]; then
        CURL_CA_OPT="$ROOT/services/secret/tls/ca.crt"
        tls_mode="deployment-ca-crt"
      elif [ -r "$ROOT/services/secret/tls/tls.crt" ]; then
        CURL_CA_OPT="$ROOT/services/secret/tls/tls.crt"
        tls_mode="deployment-tls-crt"
      fi
    fi

    probe_http() {
      name=$1
      url=$2
      expect_json_key=${3:-}
      body_file=$(mktemp)
      set -- curl -sS --max-time "$TIMEOUT" -o "$body_file" -w '%{http_code}'
      if [ -n "$TARGET_ADDRESS" ]; then
        resolve_info=$(python3 -B - "$url" "$TARGET_ADDRESS" <<'PY'
import sys
from urllib.parse import urlsplit
parsed = urlsplit(sys.argv[1])
host = parsed.hostname or ""
port = parsed.port or (443 if parsed.scheme == "https" else 80)
if host:
    print(f"{host}|{host}:{port}:{sys.argv[2]}")
PY
        )
        if [ -n "$resolve_info" ]; then
          resolve_host=${resolve_info%%|*}
          resolve_spec=${resolve_info#*|}
          set -- "$@" --resolve "$resolve_spec" --noproxy "$resolve_host"
        fi
      fi
      if [ -n "$CURL_CA_OPT" ]; then
        set -- "$@" --cacert "$CURL_CA_OPT"
      elif [ "$INSECURE" -eq 1 ]; then
        set -- "$@" -k
        tls_mode="insecure"
      fi
      code=$("$@" "$url" 2>"$body_file.err") || {
        err_msg=$(tr '\n' ' ' < "$body_file.err" | sed 's/[[:space:]]\+/ /g')
        rm -f "$body_file" "$body_file.err"
        record_check FAIL "$name" "request failed ($tls_mode) url=$url err=$err_msg"
        return 0
      }
      rm -f "$body_file.err"
      case "$code" in
        200)
          if [ -n "$expect_json_key" ]; then
            if python3 -B - "$body_file" "$expect_json_key" <<'PY' >/dev/null 2>&1; then
import json, sys
data = json.load(open(sys.argv[1], 'r', encoding='utf-8'))
assert isinstance(data, dict) and sys.argv[2] in data and data[sys.argv[2]]
PY
              record_check PASS "$name" "HTTP $code ($tls_mode) key=$expect_json_key"
            else
              record_check FAIL "$name" "HTTP $code missing expected JSON key=$expect_json_key at $url"
            fi
          else
            record_check PASS "$name" "HTTP $code ($tls_mode)"
          fi
          ;;
        404)
          if [ "$name" = "http_oidc_discovery" ] && [ ! -s "$body_file" ]; then
            record_check PASS "$name" "HTTP $code ($tls_mode) default-off"
          else
            record_check FAIL "$name" "unexpected HTTP $code ($tls_mode) at $url"
          fi
          ;;
        *)
          record_check FAIL "$name" "unexpected HTTP $code ($tls_mode) at $url"
          ;;
      esac
      rm -f "$body_file"
    }

    probe_http "http_portal_root" "$BASE_URL/"
    probe_http "http_oidc_discovery" "$BASE_URL/api/v1/cas/.well-known/openid-configuration" "issuer"
    probe_http "http_oidc_jwks" "$BASE_URL/api/v1/cas/oauth/jwks" "keys"
    probe_http "http_web_branding" "$BASE_URL/api/v1/web/branding/"
    if [ "$INCLUDE_APM" -eq 1 ]; then
      if [ -z "$APM_URL" ]; then
        record_check FAIL "http_apm_url" "unable to resolve --apm-url or apm.<domain> when --include-apm is set"
      else
        probe_http "http_apm_prometheus_ready" "$APM_URL/prometheus/-/ready"
        probe_http "http_apm_prometheus_targets" "$APM_URL/prometheus/api/v1/targets" "data"
        probe_http "http_apm_grafana_health" "$APM_URL/grafana/api/health" "database"
      fi
    fi
  fi
else
  record_check SKIP "http_endpoints" "skipped by --skip-http"
fi

if [ "$JSON_OUTPUT" -eq 1 ]; then
  python3 -B - "$CHECKS_FILE" "$FAIL_COUNT" "${RESOLVED_DOMAIN:-}" "${BASE_URL:-}" "$ROOT" "${APM_URL:-}" <<'PY'
import json, sys
checks = []
with open(sys.argv[1], 'r', encoding='utf-8') as f:
    for line in f:
        line = line.rstrip('\n')
        if not line:
            continue
        status, name, detail = line.split('\t', 2)
        checks.append({'status': status, 'name': name, 'detail': detail})
fail_count = int(sys.argv[2])
payload = {
    'passed': fail_count == 0,
    'failCount': fail_count,
    'domain': sys.argv[3],
    'baseUrl': sys.argv[4],
    'root': sys.argv[5],
    'checks': checks,
}
if sys.argv[6]:
    payload['apmUrl'] = sys.argv[6]
print(json.dumps(payload, ensure_ascii=False, indent=2))
PY
fi

[ "$FAIL_COUNT" -eq 0 ]
