#!/bin/sh

# Produces an offline package from static platform/App inputs and every image
# referenced by the initialized deployment. Generated data, credentials and
# runtime artifacts are never packaged.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$ROOT/scripts/lifecycle-lock.sh"
. "$ROOT/scripts/image-refresh.sh"
RELEASE_PATH="$ROOT/release"
ENV_FILE="$ROOT/services/.env"
INITIAL_RELEASE_VERSION=0.0.1
RELEASE_VERSION=$INITIAL_RELEASE_VERSION

command -v docker >/dev/null 2>&1 || { echo 'docker is required' >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo 'jq is required' >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo 'python3 is required' >&2; exit 1; }
[ -f "$ENV_FILE" ] || { echo 'deployment is not initialized; run ./initialize.sh first' >&2; exit 1; }
[ -f "$ROOT/services/runtime/oem/oem.json" ] || { echo 'effective OEM package is unavailable; run ./initialize.sh first' >&2; exit 1; }

deployment_lock_lifecycle "$ROOT"
docker compose version >/dev/null 2>&1 || { echo 'docker compose plugin is required' >&2; exit 1; }

images_file=$(mktemp)
export_list=$(mktemp)
metadata_file=$(mktemp)
archive=""
RELEASE_CLEANUP=true
ARCHIVE_CLEANUP=false
cleanup_release_stage() {
  rm -f "$images_file" "$export_list" "$metadata_file"
  if [ "${RELEASE_CLEANUP:-false}" = true ] && [ -n "${RELEASE_PATH:-}" ]; then
    rm -rf "$RELEASE_PATH"
  fi
  if [ "${ARCHIVE_CLEANUP:-false}" = true ] && [ -n "${archive:-}" ]; then
    rm -f "$archive"
  fi
}
trap cleanup_release_stage EXIT HUP INT TERM

rm -rf "$RELEASE_PATH"
mkdir -p "$RELEASE_PATH/images" "$RELEASE_PATH/services"

for directory in compose platform; do
  source="$ROOT/services/$directory"
  [ -d "$source" ] || { echo "required deployment directory is unavailable: $source" >&2; exit 1; }
  cp -R "$source" "$RELEASE_PATH/services/"
done

copy_static_config() {
  src_cfg="$ROOT/services/config"
  dst_cfg="$RELEASE_PATH/services/config"
  [ -d "$src_cfg" ] || { echo "required configuration directory is unavailable: $src_cfg" >&2; exit 1; }
  mkdir -p "$dst_cfg/base/bootstrap" "$dst_cfg/cas" "$dst_cfg/legal" \
    "$dst_cfg/prometheus" "$dst_cfg/grafana" "$dst_cfg/traefik/dynamic"

  [ -f "$src_cfg/base/application.toml" ] || { echo "base application configuration is unavailable: $src_cfg/base/application.toml" >&2; exit 1; }
  cp "$src_cfg/base/application.toml" "$dst_cfg/base/application.toml"
  for app_dir in "$src_cfg/base/bootstrap/"*; do
    [ -d "$app_dir" ] || continue
    [ -f "$app_dir/app.json" ] || continue
    app_name=$(basename "$app_dir")
    mkdir -p "$dst_cfg/base/bootstrap/$app_name"
    cp "$app_dir/app.json" "$dst_cfg/base/bootstrap/$app_name/app.json"
  done

  [ -f "$src_cfg/cas/application.toml" ] || { echo "CAS application configuration is unavailable: $src_cfg/cas/application.toml" >&2; exit 1; }
  cp "$src_cfg/cas/application.toml" "$dst_cfg/cas/application.toml"

  if [ -d "$src_cfg/legal" ]; then
    cp -R "$src_cfg/legal/." "$dst_cfg/legal/"
  fi
  if [ -f "$src_cfg/prometheus/prometheus.yml" ]; then
    cp "$src_cfg/prometheus/prometheus.yml" "$dst_cfg/prometheus/prometheus.yml"
  fi
  if [ -d "$src_cfg/grafana/dashboards" ]; then
    cp -R "$src_cfg/grafana/dashboards" "$dst_cfg/grafana/dashboards"
  fi
  if [ -d "$src_cfg/grafana/provisioning" ]; then
    cp -R "$src_cfg/grafana/provisioning" "$dst_cfg/grafana/provisioning"
  fi

  [ -f "$src_cfg/traefik/traefik.toml" ] || { echo "Traefik configuration is unavailable: $src_cfg/traefik/traefik.toml" >&2; exit 1; }
  cp "$src_cfg/traefik/traefik.toml" "$dst_cfg/traefik/traefik.toml"
  for route_file in "$src_cfg/traefik/dynamic/"*.toml; do
    [ -f "$route_file" ] || continue
    cp "$route_file" "$dst_cfg/traefik/dynamic/"
  done
}

copy_static_config

# Release the product identity that is actually active, including an external
# --oem package and the final domain override. This keeps offline ingress,
# authentication and browser branding on one deployment contract.
cp -R "$ROOT/services/runtime/oem" "$RELEASE_PATH/services/oem"
cp "$ROOT/services/.env.example" "$ROOT/services/runtime.env.example" "$RELEASE_PATH/services/"
# Canonical platform docs/ stay in the source tree; README.md carries offline
# operational instructions, matching static delivery assembly.
# Standard releases copy only formal apps/{releases,deployments}; simulated app
# archives under apps/models and host runtime/data trees are never packaged.
if [ -d "$ROOT/apps" ]; then
  mkdir -p "$RELEASE_PATH/apps"
  for directory in releases deployments; do
    [ -d "$ROOT/apps/$directory" ] || continue
    cp -R "$ROOT/apps/$directory" "$RELEASE_PATH/apps/"
  done
fi

for file in README.md load.sh reset.sh initialize.sh uninitialize.sh start.sh stop.sh release.sh backup.sh restore.sh; do
  cp "$ROOT/$file" "$RELEASE_PATH/"
done

copy_runtime_scripts() {
  src_scripts="$ROOT/scripts"
  dst_scripts="$RELEASE_PATH/scripts"
  [ -d "$src_scripts" ] && [ ! -L "$src_scripts" ] || {
    echo "required runtime scripts directory is unavailable: $src_scripts" >&2
    exit 1
  }
  mkdir -p "$dst_scripts"
  for script_name in \
    application-config-preflight.py \
    application-runtime-layout.sh \
    deployment-domain.sh \
    deployment-health.sh \
    deployment-legal.sh \
    deployment-mode.sh \
    deployment-oem.sh \
    deployment-preflight.sh \
    deployment-python.sh \
    deployment-tls.sh \
    deployment_toml.py \
    foundation-database.sh \
    foundation_storage.py \
    image-refresh.sh \
    lifecycle-lock.sh \
    log-retention.sh \
    native-runtime-refresh.py \
    native-runtime-start.sh \
    native-runtime-stop.sh \
    platform-snapshot.py \
    reload-traefik-tls.sh \
    requirements.txt \
    runtime-instance.sh \
    runtime-traefik.sh \
    runtime-validation.sh
  do
    src="$src_scripts/$script_name"
    [ ! -L "$src" ] && [ -f "$src" ] || {
      echo "required runtime script is unavailable: $src" >&2
      exit 1
    }
    cp "$src" "$dst_scripts/$script_name"
  done
}

copy_runtime_scripts

# Source configuration contains no generated credentials. Retain this cleanup
# so packaging remains safe even if an operator accidentally edited a static
# base bootstrap file on a prepared host.
if [ -f "$RELEASE_PATH/services/config/base/application.toml" ]; then
  sed -i -E 's/^(password[[:space:]]*=[[:space:]]*).*/\1""/' "$RELEASE_PATH/services/config/base/application.toml"
fi
if [ -d "$RELEASE_PATH/services/config/base/bootstrap" ]; then
  find "$RELEASE_PATH/services/config/base/bootstrap" -name app.json -type f -exec \
    sed -i -E -e 's/("username"[[:space:]]*:[[:space:]]*)"[^"]*"/\1""/g' \
      -e 's/("password"[[:space:]]*:[[:space:]]*)"[^"]*"/\1""/g' {} +
fi

PYTHONPATH="$ROOT/scripts${PYTHONPATH:+:$PYTHONPATH}" PYTHONDONTWRITEBYTECODE=1 \
python3 -B - "$RELEASE_PATH" <<'PYHYGIENE'
import json
from pathlib import Path
import re
import sys

from deployment_toml import tomllib

release_root = Path(sys.argv[1])
secret_keys = {"password", "clientsecret", "privatekey", "accesstoken", "refreshtoken"}
pem_pattern = re.compile(rb"-----BEGIN (?:RSA |EC |OPENSSH )?PRIVATE KEY-----\r?\n")

def check_secret_values(value, source):
    if isinstance(value, dict):
        for key, child in value.items():
            if key.lower() in secret_keys and child:
                raise SystemExit(f"staged release contains nonempty secret field {key!r}: {source}")
            check_secret_values(child, source)
    elif isinstance(value, list):
        for child in value:
            check_secret_values(child, source)

def strict_json_pairs(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise SystemExit(f"duplicate JSON key {key!r} in release input")
        obj[key] = val
    return obj

scan_roots = [
    release_root / "services/config",
    release_root / "services/platform",
    release_root / "services/oem",
    release_root / "apps/releases",
    release_root / "apps/deployments",
]
for scan_root in scan_roots:
    if not scan_root.exists():
        continue
    if scan_root.is_symlink():
        raise SystemExit(f"staged release symlink is not allowed: {scan_root}")
    for path in sorted(scan_root.rglob("*")):
        if path.is_symlink():
            raise SystemExit(f"staged release symlink is not allowed: {path}")
        if not path.is_file():
            continue
        raw = path.read_bytes()
        if pem_pattern.search(raw):
            raise SystemExit(f"private key material cannot be packaged: {path}")
        if scan_root in (release_root / "services/config", release_root / "services/platform"):
            if path.suffix == ".json":
                check_secret_values(json.loads(raw.decode(), object_pairs_hook=strict_json_pairs), path)
            elif path.suffix == ".toml":
                check_secret_values(tomllib.loads(raw.decode()), path)

for env_name in (".env.example", "runtime.env.example"):
    env_path = release_root / "services" / env_name
    for line in env_path.read_text().splitlines():
        if "=" not in line or line.lstrip().startswith("#"):
            continue
        key, val = line.split("=", 1)
        if any(part in key.upper() for part in ("PASSWORD", "TOKEN", "PRIVATE_KEY", "CLIENT_SECRET")) and val not in ("", "CHANGE_ME"):
            raise SystemExit(f"environment template contains nonempty secret {key!r}: {env_path}")
PYHYGIENE

deployment_image_lines() {
  docker compose --profile installer --env-file "$ENV_FILE" -f "$ROOT/services/compose/core/foundation/docker-compose.yaml" run --pull never --rm --no-deps \
    --entrypoint /var/app/deployment-manifest-check magicinstaller \
    --format=image-lines "$1" "$2"
}

docker compose --profile installer --env-file "$ENV_FILE" -f "$ROOT/services/compose/core/foundation/docker-compose.yaml" run --pull never --rm --no-deps \
  --entrypoint /var/app/oem-check magicinstaller "$RELEASE_PATH/services/oem" >/dev/null

append_deployment_plan_images() {
  plan_release_root=$1
  plan_deployment_root=$2
  [ -d "$plan_release_root" ] && [ -d "$plan_deployment_root" ] || return 0
  plan_image_lines=$(deployment_image_lines "$plan_release_root" "$plan_deployment_root")
  while IFS='	' read -r application image digest; do
    [ -n "$image" ] || continue
    printf '%s\n' "$image" >> "$images_file"
  done <<EOF
$plan_image_lines
EOF
}

# Collect only static Compose images, static deployment plans, and platform
# lifecycle helper images; never pull host-installed testing apps into releases.
deployment_collect_compose_images "$images_file" "$ENV_FILE" "$ROOT/services/compose/core/foundation/docker-compose.yaml"
deployment_collect_compose_images "$images_file" "$ENV_FILE" "$ROOT/services/compose/entry/docker-compose.yaml"
deployment_collect_compose_directory_images "$images_file" "$ENV_FILE" "$ROOT/services/compose/apm"
append_deployment_plan_images "$ROOT/services/platform/releases" "$ROOT/services/platform/deployments"
append_deployment_plan_images "$ROOT/apps/releases" "$ROOT/apps/deployments"

# Installer and alpine health/reset helpers are invoked outside default Compose
# service graphs and are required to validate, initialize, start, and reset offline.
printf '%s\n' docker.io/muidea/magicinstaller:master >> "$images_file"
printf '%s\n' docker.io/alpine:3.22.0 >> "$images_file"

normalize_images_list() {
  PYTHONDONTWRITEBYTECODE=1 python3 -B - "$images_file" <<'PYNORM'
from pathlib import Path
import sys

path = Path(sys.argv[1])
selected = {}
for raw_line in path.read_text().splitlines():
    image = raw_line.strip()
    if not image:
        continue
    if "@" in image:
        raise SystemExit(f"digest-pinned image is not supported in release lock: {image}")
    last_slash = image.rfind("/")
    colon = image.find(":", last_slash + 1)
    if colon <= 0 or colon == len(image) - 1:
        raise SystemExit(f"release image must specify an explicit reference and tag: {image}")
    reference = image[:colon]
    tag = image[colon + 1:]
    canonical = (reference[len("docker.io/"):] if reference.startswith("docker.io/") else reference, tag)
    existing = selected.get(canonical)
    if existing is None or (not existing.startswith("docker.io/") and image.startswith("docker.io/")):
        selected[canonical] = image

path.write_text("".join(f"{selected[key]}\n" for key in sorted(selected)))
PYNORM
}

normalize_images_list

image_id() {
  image=$1
  digest=$(docker image inspect --format '{{.Id}}' "$image" 2>/dev/null || true)
  [ -n "$digest" ] || { echo "cannot resolve local image ID: $image" >&2; return 1; }
  printf '%s\n' "$digest"
}

export_release_images() {
  : > "$export_list"
  while IFS= read -r image; do
    [ -n "$image" ] || continue
    local_digest=$(image_id "$image") || return 1
    archive_name=$(printf '%s' "$image" | tr '/:@' '_')
    archive_path="$RELEASE_PATH/images/$archive_name.tar"
    docker save "$image" -o "$archive_path"
    after_digest=$(image_id "$image") || return 1
    [ "$after_digest" = "$local_digest" ] || {
      echo "image digest drifted during archive export for $image: $after_digest != $local_digest" >&2
      return 1
    }
    printf '%s\t%s\t%s\n' "$image" "$local_digest" "$archive_path" >> "$export_list"
  done < "$images_file"
}

extract_archive_digests() {
  PYTHONDONTWRITEBYTECODE=1 python3 -B - "$export_list" "$metadata_file" <<'PYMETA'
import hashlib
import json
from pathlib import Path
import re
import sys
import tarfile

export_rows = Path(sys.argv[1]).read_text().splitlines()
meta_out = Path(sys.argv[2])
digest_re = re.compile(r"^sha256:[0-9a-f]{64}$")
result = {}

def read_blob(tf, blob_digest):
    if not digest_re.match(blob_digest):
        raise SystemExit(f"invalid OCI blob digest: {blob_digest}")
    blob_hex = blob_digest.split(":", 1)[1]
    raw = tf.extractfile(f"blobs/sha256/{blob_hex}").read()
    actual = "sha256:" + hashlib.sha256(raw).hexdigest()
    if actual != blob_digest:
        raise SystemExit(f"tar blob checksum mismatch: expected {blob_digest}, got {actual}")
    return raw

def manifest_links_config(tf, manifest_obj, config_digest):
    cfg = manifest_obj.get("config")
    if isinstance(cfg, dict):
        return cfg.get("digest") == config_digest
    manifests = manifest_obj.get("manifests")
    if isinstance(manifests, list):
        for desc in manifests:
            if not isinstance(desc, dict) or not isinstance(desc.get("digest"), str):
                continue
            member_path = "blobs/sha256/" + desc["digest"].split(":", 1)[-1]
            try:
                tf.getmember(member_path)
            except KeyError:
                continue
            child = json.loads(read_blob(tf, desc["digest"]).decode())
            if manifest_links_config(tf, child, config_digest):
                return True
    return False

for row in export_rows:
    if not row.strip():
        continue
    image, local_id, archive_path = row.split("\t", 2)
    with tarfile.open(archive_path, "r:*") as tf:
        mf_list = json.loads(tf.extractfile("manifest.json").read().decode())
        if not isinstance(mf_list, list) or len(mf_list) != 1:
            raise SystemExit(f"invalid manifest.json in exported archive for {image}")
        cfg_rel = mf_list[0]["Config"]
        cfg_bytes = tf.extractfile(cfg_rel).read()
        config_digest = "sha256:" + hashlib.sha256(cfg_bytes).hexdigest()
        cfg_name = Path(cfg_rel).name
        if cfg_rel.startswith("blobs/sha256/"):
            expected_name = config_digest.split(":", 1)[1]
        elif cfg_name.endswith(".json"):
            expected_name = config_digest.split(":", 1)[1] + ".json"
        else:
            expected_name = cfg_name
        if cfg_name != expected_name:
            raise SystemExit(f"config blob digest mismatch in archive for {image}: {cfg_rel} != {config_digest}")

        idx = json.loads(tf.extractfile("index.json").read().decode())
        manifests = idx.get("manifests") if isinstance(idx, dict) else None
        if not isinstance(manifests, list) or len(manifests) != 1:
            raise SystemExit(f"invalid OCI index.json in exported archive for {image}")
        manifest_digest = manifests[0].get("digest", "")
        manifest_obj = json.loads(read_blob(tf, manifest_digest).decode())
        if not manifest_links_config(tf, manifest_obj, config_digest):
            raise SystemExit(f"OCI manifest {manifest_digest} does not bind config {config_digest} for {image}")

        if local_id not in (config_digest, manifest_digest):
            raise SystemExit(
                f"local image digest mismatch for {image}: local={local_id} config={config_digest} manifest={manifest_digest}"
            )
    canonical = image[len("docker.io/"):] if image.startswith("docker.io/") else image
    result[canonical] = {"digest": config_digest, "manifestDigest": manifest_digest}

meta_out.write_text(json.dumps(result, indent=2) + "\n")
PYMETA
}

export_release_images
extract_archive_digests

image_meta_field() {
  lookup_image=$1
  field=$2
  canonical_image=${lookup_image#docker.io/}
  val=$(jq -er --arg img "$canonical_image" --arg field "$field" '.[$img][$field] // empty' "$metadata_file" 2>/dev/null || true)
  [ -n "$val" ] || { echo "verified archive metadata is unavailable for $lookup_image ($field)" >&2; return 1; }
  printf '%s\n' "$val"
}

json_replace() {
  target_file=$1
  shift
  tmp_json=$(mktemp "$(dirname "$target_file")/.json-update.XXXXXX")
  jq "$@" "$target_file" > "$tmp_json" || {
    rm -f "$tmp_json"
    return 1
  }
  mv "$tmp_json" "$target_file"
}

release_image_snapshot() {
  release_root=$1 deployment_root=$2
  [ -d "$release_root" ] && [ -d "$deployment_root" ] || return 0
  for deployment_manifest in "$deployment_root"/*/app.json; do
    [ -f "$deployment_manifest" ] || continue
    application=$(basename "$(dirname "$deployment_manifest")")
    current_version=$(jq -er '.releaseRef.version // empty' "$deployment_manifest" 2>/dev/null || true)
    [ -n "$current_version" ] || { echo "releaseRef version is missing: $deployment_manifest" >&2; return 1; }
    [ "$current_version" = "$INITIAL_RELEASE_VERSION" ] || {
      echo "development releaseRef must remain at initial version $INITIAL_RELEASE_VERSION: $deployment_manifest" >&2
      return 1
    }
    current_root="$release_root/$application/$current_version"
    image_manifest="$current_root/image.json"
    [ -f "$image_manifest" ] || { echo "image manifest is missing: $image_manifest" >&2; return 1; }
    reference=$(jq -er '.reference // empty' "$image_manifest" 2>/dev/null || true)
    tag=$(jq -er '.tag // empty' "$image_manifest" 2>/dev/null || true)
    [ -n "$reference" ] && [ -n "$tag" ] || { echo "image reference/tag is incomplete: $image_manifest" >&2; return 1; }
    image="$reference:$tag"
    digest=$(image_meta_field "$image" digest) || return 1
    manifest_digest=$(image_meta_field "$image" manifestDigest) || return 1
    snapshot_root="$release_root/$application/$RELEASE_VERSION"
    [ "$snapshot_root" = "$current_root" ] || { echo "initial release snapshot path is inconsistent: $snapshot_root" >&2; return 1; }
    json_replace "$snapshot_root/image.json" --arg digest "$digest" --arg manifest "$manifest_digest" \
      '.digest = $digest | .manifestDigest = $manifest'
    json_replace "$snapshot_root/release.json" --arg version "$RELEASE_VERSION" --arg digest "$digest" \
      '.version = $version | .imageDigest = $digest'
    json_replace "$deployment_manifest" --arg version "$RELEASE_VERSION" '.releaseRef.version = $version'
    printf 'Refreshed initial release snapshot: %s %s (%s / %s)\n' "$application" "$RELEASE_VERSION" "$digest" "$manifest_digest"
  done
}

release_image_snapshot "$RELEASE_PATH/services/platform/releases" "$RELEASE_PATH/services/platform/deployments"
release_image_snapshot "$RELEASE_PATH/apps/releases" "$RELEASE_PATH/apps/deployments"

generate_image_lock() {
  lock_file="$RELEASE_PATH/services/images.lock.json"
  entries_file=$(mktemp)
  while IFS= read -r image; do
    [ -n "$image" ] || continue
    digest=$(image_meta_field "$image" digest) || { rm -f "$entries_file"; return 1; }
    manifest_digest=$(image_meta_field "$image" manifestDigest) || { rm -f "$entries_file"; return 1; }
    tag=${image##*/}
    tag=${tag##*:}
    reference=${image%:"$tag"}
    jq -nc --arg name "$image" --arg ref "$reference" --arg tag "$tag" --arg digest "$digest" --arg manifest "$manifest_digest" \
      '{name:$name,reference:$ref,tag:$tag,digest:$digest,manifestDigest:$manifest}' >> "$entries_file"
  done < "$images_file"
  jq -s '{apiVersion:"magic.images.lock/v1",images:.}' "$entries_file" > "$lock_file"
  rm -f "$entries_file"
}

generate_image_lock

# Validate the staged platform plan after the initial-version snapshots refresh.
docker compose --profile installer --env-file "$ENV_FILE" -f "$ROOT/services/compose/core/foundation/docker-compose.yaml" run --pull never --rm --no-deps \
  --entrypoint /var/app/deployment-manifest-check magicinstaller \
  "$RELEASE_PATH/services/platform/releases" "$RELEASE_PATH/services/platform/deployments" >/dev/null
if [ -d "$RELEASE_PATH/apps/releases" ] && [ -d "$RELEASE_PATH/apps/deployments" ]; then
  docker compose --profile installer --env-file "$ENV_FILE" -f "$ROOT/services/compose/core/foundation/docker-compose.yaml" run --pull never --rm --no-deps \
    --entrypoint /var/app/deployment-manifest-check magicinstaller \
    "$RELEASE_PATH/apps/releases" "$RELEASE_PATH/apps/deployments" >/dev/null
fi
docker compose --profile installer --env-file "$ENV_FILE" -f "$ROOT/services/compose/core/foundation/docker-compose.yaml" run --pull never --rm --no-deps \
  --entrypoint /var/app/deployment-image-lock-check magicinstaller \
  "$RELEASE_PATH/services/images.lock.json" >/dev/null

archive="$ROOT/platform$(date +%Y%m%d_%H%M%S).tgz"
ARCHIVE_CLEANUP=true
tar -czf "$archive" -C "$ROOT" release
ARCHIVE_CLEANUP=false
rm -rf "$RELEASE_PATH"
RELEASE_CLEANUP=false
printf 'offline package created: %s\n' "$archive"
