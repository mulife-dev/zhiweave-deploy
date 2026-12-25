#!/bin/sh

# Read-only pre-deployment preflight checks for magicPlatform hosts and release bundles.
set -eu
export PYTHONDONTWRITEBYTECODE=1

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DEFAULT_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

. "$SCRIPT_DIR/deployment-mode.sh"
. "$SCRIPT_DIR/deployment-python.sh"
. "$SCRIPT_DIR/deployment-oem.sh"
. "$SCRIPT_DIR/deployment-domain.sh"
. "$SCRIPT_DIR/deployment-tls.sh"

usage() {
  cat <<'EOF'
Usage: deployment-preflight.sh [options]

Options:
  --root <dir>             magicPlatform root (default: script parent)
  --mode <mode>            deployment mode: release | development
  --domain <fqdn>          target base domain override
  --oem <dir>              OEM directory containing oem.json
  --tls-dir <dir>          TLS secret directory (default: <root>/services/secret/tls)
  --require-tls            fail if TLS certificate/key pair is absent
  --skip-docker            skip Docker / Compose binary & image inspect checks
  --allow-missing-lock     do not fail if release services/images.lock.json is absent
  --json                   emit machine-readable JSON summary
  -h, --help               show this help message
EOF
}

ROOT="$DEFAULT_ROOT"
MODE_OVERRIDE=""
DOMAIN_OVERRIDE=""
OEM_DIR=""
TLS_DIR=""
REQUIRE_TLS=0
SKIP_DOCKER=0
ALLOW_MISSING_LOCK=0
JSON_OUTPUT=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root)
      [ "$#" -ge 2 ] || { echo "missing value for --root" >&2; exit 2; }
      ROOT=$(CDPATH= cd -- "$2" && pwd)
      shift 2
      ;;
    --mode)
      [ "$#" -ge 2 ] || { echo "missing value for --mode" >&2; exit 2; }
      MODE_OVERRIDE=$2
      shift 2
      ;;
    --domain)
      [ "$#" -ge 2 ] || { echo "missing value for --domain" >&2; exit 2; }
      DOMAIN_OVERRIDE=$2
      shift 2
      ;;
    --oem)
      [ "$#" -ge 2 ] || { echo "missing value for --oem" >&2; exit 2; }
      OEM_DIR=$2
      shift 2
      ;;
    --tls-dir)
      [ "$#" -ge 2 ] || { echo "missing value for --tls-dir" >&2; exit 2; }
      TLS_DIR=$2
      shift 2
      ;;
    --require-tls)
      REQUIRE_TLS=1
      shift
      ;;
    --skip-docker)
      SKIP_DOCKER=1
      shift
      ;;
    --allow-missing-lock)
      ALLOW_MISSING_LOCK=1
      shift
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

[ -n "$TLS_DIR" ] || TLS_DIR="$ROOT/services/secret/tls"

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

if [ -n "$MODE_OVERRIDE" ]; then
  if MAGIC_DEPLOYMENT_MODE="$MODE_OVERRIDE" DEPLOYMENT_MODE=$(MAGIC_DEPLOYMENT_MODE="$MODE_OVERRIDE" deployment_mode 2>/dev/null); then
    record_check PASS "deployment_mode" "mode=$DEPLOYMENT_MODE"
  else
    DEPLOYMENT_MODE="$MODE_OVERRIDE"
    record_check FAIL "deployment_mode" "invalid mode: $MODE_OVERRIDE"
  fi
else
  if DEPLOYMENT_MODE=$(deployment_mode 2>/dev/null); then
    record_check PASS "deployment_mode" "mode=$DEPLOYMENT_MODE"
  else
    DEPLOYMENT_MODE="invalid"
    record_check FAIL "deployment_mode" "invalid MAGIC_DEPLOYMENT_MODE"
  fi
fi

missing_tools=""
for tool in sh python3 jq openssl curl sed grep; do
  command -v "$tool" >/dev/null 2>&1 || missing_tools="$missing_tools $tool"
done
if [ -n "$missing_tools" ]; then
  record_check FAIL "required_tools" "missing tools:$missing_tools"
else
  record_check PASS "required_tools" "sh python3 jq openssl curl present"
fi

if command -v python3 >/dev/null 2>&1; then
  if deployment_require_python "$ROOT" >/dev/null 2>&1; then
    record_check PASS "python_toml_helper" "deployment_toml.py functional"
  else
    record_check FAIL "python_toml_helper" "python3 tomllib/tomli helper unavailable"
  fi
fi

if [ "$SKIP_DOCKER" -eq 0 ]; then
  if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    record_check PASS "docker_daemon" "docker and docker compose reachable"
  else
    record_check FAIL "docker_daemon" "docker daemon or docker compose unavailable"
  fi
else
  record_check SKIP "docker_daemon" "skipped by --skip-docker"
fi

missing_inputs=""
for rel in \
  initialize.sh \
  start.sh \
  services/.env.example \
  services/runtime.env.example \
  services/compose/core/foundation/docker-compose.yaml \
  services/compose/entry/docker-compose.yaml \
  services/compose/apm/docker-compose.yaml \
  services/platform/deployments/magicPanel/app.json; do
  [ -f "$ROOT/$rel" ] || missing_inputs="$missing_inputs $rel"
done
if [ -n "$missing_inputs" ]; then
  record_check FAIL "static_inputs" "missing static files:$missing_inputs"
else
  record_check PASS "static_inputs" "required static templates and compose manifests present"
fi

if [ -L "$ROOT" ] || [ -L "$ROOT/services" ]; then
  record_check FAIL "root_permissions" "deployment root or services directory must not be a symlink"
elif [ -w "$ROOT" ] && [ -w "$ROOT/services" ]; then
  record_check PASS "root_permissions" "writable deployment root owned without symlinks"
else
  record_check FAIL "root_permissions" "deployment root or services directory not writable by uid=$(id -u)"
fi

ENV_FILE="$ROOT/services/.env"
CORE_ENV_FILE="$ROOT/services/runtime/core/.env"
if [ -f "$ENV_FILE" ]; then
  env_uid=$(env_value DEPLOYMENT_UID "$ENV_FILE")
  current_uid=$(id -u)
  if [ -n "$env_uid" ] && [ "$env_uid" != "$current_uid" ]; then
    record_check FAIL "owner_uid" "current uid=$current_uid differs from services/.env DEPLOYMENT_UID=$env_uid"
  else
    record_check PASS "owner_uid" "matches initialized uid=$current_uid"
  fi
  if [ -f "$CORE_ENV_FILE" ]; then
    record_check PASS "core_runtime_env" "services/runtime/core/.env present"
  else
    record_check FAIL "core_runtime_env" "services/.env present but services/runtime/core/.env missing"
  fi
else
  record_check SKIP "owner_uid" "services/.env not initialized yet"
fi

RESOLVED_OEM_DIR=""
if [ -n "$OEM_DIR" ]; then
  RESOLVED_OEM_DIR=$OEM_DIR
elif [ -d "$ROOT/services/runtime/oem" ] && [ -f "$ROOT/services/runtime/oem/oem.json" ]; then
  RESOLVED_OEM_DIR="$ROOT/services/runtime/oem"
else
  RESOLVED_OEM_DIR="$ROOT/services/oem"
fi
OEM_MANIFEST="$RESOLVED_OEM_DIR/oem.json"

if [ -f "$OEM_MANIFEST" ] && (cd "$ROOT" && deployment_validate_oem "$OEM_MANIFEST" >/dev/null 2>&1); then
  record_check PASS "oem_manifest" "validated $OEM_MANIFEST"
else
  record_check FAIL "oem_manifest" "invalid or missing OEM manifest: $OEM_MANIFEST"
fi

RESOLVED_DOMAIN="$DOMAIN_OVERRIDE"
if [ -z "$RESOLVED_DOMAIN" ] && [ -f "$ENV_FILE" ]; then
  RESOLVED_DOMAIN=$(env_value DOMAIN_NAME "$ENV_FILE")
fi
if [ -z "$RESOLVED_DOMAIN" ] && [ -f "$OEM_MANIFEST" ]; then
  RESOLVED_DOMAIN=$(deployment_oem_domain "$OEM_MANIFEST" 2>/dev/null || true)
fi
if [ -z "$RESOLVED_DOMAIN" ]; then
  RESOLVED_DOMAIN=$(env_value DOMAIN_NAME "$ROOT/services/.env.example")
fi

if [ -n "$RESOLVED_DOMAIN" ] && deployment_validate_domain "$RESOLVED_DOMAIN" >/dev/null 2>&1; then
  record_check PASS "domain" "domain=$RESOLVED_DOMAIN"
else
  record_check FAIL "domain" "invalid or empty domain: ${RESOLVED_DOMAIN:-<empty>}"
fi

LOCK_FILE="$ROOT/services/images.lock.json"
if [ "$DEPLOYMENT_MODE" = "release" ]; then
  if [ -f "$LOCK_FILE" ] && [ ! -L "$LOCK_FILE" ]; then
    lock_info=$(python3 -B - "$LOCK_FILE" <<'PY' 2>/dev/null || true
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
data = json.loads(p.read_text(encoding='utf-8'))
images = data.get('images')
if not isinstance(images, (list, dict)) or len(images) == 0:
    raise SystemExit(1)
refs = []
if isinstance(images, list):
    for item in images:
        if isinstance(item, dict):
            ref = item.get('reference') or item.get('image') or ''
            tag = item.get('tag') or ''
            if ref and tag and ':' not in ref.rsplit('/', 1)[-1]:
                ref = f'{ref}:{tag}'
        else:
            ref = str(item)
        if ref:
            refs.append(ref)
elif isinstance(images, dict):
    for k, v in images.items():
        if not k:
            continue
        if isinstance(v, dict):
            ref = v.get('reference') or k
            tag = v.get('tag') or ''
            if tag and ':' not in ref.rsplit('/', 1)[-1]:
                ref = f'{ref}:{tag}'
            refs.append(ref)
        else:
            refs.append(str(k))
print(len(refs))
for r in refs:
    print(r)
PY
)
    lock_count=$(printf '%s\n' "$lock_info" | head -n 1)
    if [ -n "$lock_count" ] && [ "$lock_count" -gt 0 ] 2>/dev/null; then
      record_check PASS "images_lock" "validated $LOCK_FILE ($lock_count images)"
      if [ "$SKIP_DOCKER" -eq 0 ] && command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
        missing_images=""
        for ref in $(printf '%s\n' "$lock_info" | tail -n +2); do
          docker image inspect "$ref" >/dev/null 2>&1 || missing_images="$missing_images $ref"
        done
        if [ -n "$missing_images" ]; then
          record_check FAIL "local_images" "missing local release images (run ./load.sh):$missing_images"
        else
          record_check PASS "local_images" "all $lock_count lock images exist in local Docker daemon"
        fi
      fi
    else
      record_check FAIL "images_lock" "invalid or empty images.lock.json: $LOCK_FILE"
    fi
  elif [ "$ALLOW_MISSING_LOCK" -eq 1 ]; then
    record_check SKIP "images_lock" "services/images.lock.json absent (allowed by --allow-missing-lock)"
  else
    record_check FAIL "images_lock" "release mode requires services/images.lock.json (run ./release.sh package + ./load.sh or set MAGIC_DEPLOYMENT_MODE=development)"
  fi
else
  record_check SKIP "images_lock" "skipped in development mode"
fi

if [ -e "$TLS_DIR/traefik-acme.toml" ] || [ -e "$TLS_DIR/tls.crt" ] || [ -e "$TLS_DIR/tls.key" ] || [ -e "$TLS_DIR/ca.crt" ]; then
  if [ -n "$RESOLVED_DOMAIN" ] && deployment_validate_tls "$RESOLVED_DOMAIN" "$TLS_DIR" >/dev/null 2>&1 && {
    [ -f "$TLS_DIR/traefik-acme.toml" ] || {
      openssl x509 -in "$TLS_DIR/tls.crt" -noout -checkhost "panel.$RESOLVED_DOMAIN" 2>/dev/null | grep -Fq "does match certificate" &&
      openssl x509 -in "$TLS_DIR/tls.crt" -noout -checkhost "$RESOLVED_DOMAIN" 2>/dev/null | grep -Fq "does match certificate"
    }
  }; then
    record_check PASS "tls_material" "validated TLS config/cert for $RESOLVED_DOMAIN in $TLS_DIR"
  else
    record_check FAIL "tls_material" "TLS validation failed for domain=${RESOLVED_DOMAIN:-<empty>} in $TLS_DIR"
  fi
elif [ "$REQUIRE_TLS" -eq 1 ]; then
  record_check FAIL "tls_material" "TLS material required but missing in $TLS_DIR"
else
  record_check SKIP "tls_material" "not materialized yet in $TLS_DIR (initialize.sh provisions or validates TLS)"
fi

if command -v ss >/dev/null 2>&1; then
  busy_ports=""
  traefik_running=0
  if [ "$SKIP_DOCKER" -eq 0 ] && command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'traefik'; then
    traefik_running=1
  fi
  if [ "$traefik_running" -eq 0 ]; then
    for port in 80 443; do
      if ss -H -ltn "sport = :$port" 2>/dev/null | grep -q .; then
        busy_ports="$busy_ports $port"
      fi
    done
    if [ -n "$busy_ports" ]; then
      record_check FAIL "ingress_ports" "ports already bound without traefik container:$busy_ports"
    else
      record_check PASS "ingress_ports" "ports 80 and 443 available"
    fi
  else
    record_check PASS "ingress_ports" "traefik container already running"
  fi
else
  record_check SKIP "ingress_ports" "ss utility unavailable"
fi

if [ "$JSON_OUTPUT" -eq 1 ]; then
  python3 -B - "$CHECKS_FILE" "$FAIL_COUNT" "$DEPLOYMENT_MODE" "${RESOLVED_DOMAIN:-}" "$ROOT" <<'PY'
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
print(json.dumps({
    'passed': fail_count == 0,
    'failCount': fail_count,
    'mode': sys.argv[3],
    'domain': sys.argv[4],
    'root': sys.argv[5],
    'checks': checks,
}, ensure_ascii=False, indent=2))
PY
fi

[ "$FAIL_COUNT" -eq 0 ]
