#!/bin/sh

deployment_validate_oem() {
  config=$1
  [ -f "$config" ] || {
    echo "OEM configuration is unavailable: $config" >&2
    return 1
  }
  jq -e '
    .schema == "magic.oem/v1" and
    (keys | sort == ["access", "assets", "product", "schema"]) and
    (.product | type == "object") and
    (.product | keys | sort == ["brandName", "brandingFeatureAltText", "englishName", "footerTemplate", "platformName", "platformShortName", "slogan"]) and
    ([.product.brandName, .product.platformName, .product.platformShortName,
      .product.englishName, .product.slogan, .product.brandingFeatureAltText, .product.footerTemplate] |
      all(type == "string" and length > 0 and (contains("\n") | not) and (contains("\r") | not) and (contains("\u0000") | not))) and
    (.product.brandName | length <= 80) and
    (.product.platformName | length <= 80) and
    (.product.platformShortName | length <= 24) and
    (.product.englishName | length <= 80) and
    (.product.slogan | length <= 160) and
    (.product.brandingFeatureAltText | length <= 240) and
    (.product.footerTemplate | length <= 160) and
    (.product.footerTemplate | gsub("\\{year\\}"; "") | (contains("{") or contains("}")) | not) and
    (.access.baseDomain | type == "string" and length > 0) and
    (.access | keys == ["baseDomain"]) and
    ((.assets // {}) | type == "object") and
    (.assets | keys | sort == ["brandIcon", "desktopBrandingFeature", "favicon", "mobileBrandingFeature"]) and
    ((.assets.brandIcon // "") | type == "string") and
    ((.assets.favicon // "") | type == "string") and
    ((.assets.desktopBrandingFeature // "") | type == "string") and
    ((.assets.mobileBrandingFeature // "") | type == "string") and
    (((.assets.desktopBrandingFeature // "") | length > 0) == ((.assets.mobileBrandingFeature // "") | length > 0))
  ' "$config" >/dev/null || {
    echo "OEM configuration is invalid: $config" >&2
    return 1
  }
}

deployment_select_reset_oem_config() {
  runtime_config=$1
  default_config=$2

  if [ -f "$runtime_config" ] && deployment_validate_oem "$runtime_config" >/dev/null 2>&1; then
    printf '%s\n' "$runtime_config"
    return 0
  fi

  if [ -f "$runtime_config" ]; then
    echo "generated OEM configuration does not satisfy the current contract; reset was not started" >&2
    return 1
  fi
  deployment_validate_oem "$default_config"
  printf '%s\n' "$default_config"
}

deployment_oem_domain() {
  jq -r '.access.baseDomain' "$1" | tr '[:upper:]' '[:lower:]'
}

deployment_copy_oem_asset() {
  source_root=$1
  runtime_root=$2
  ref=$3
  label=$4
  maximum_bytes=${5:-1048576}

  [ -n "$ref" ] || return 0
  case "$ref" in
    assets/*) ;;
    *) echo "OEM $label asset must use an assets/ relative path" >&2; return 1 ;;
  esac
  case "/$ref/" in
    */../*|*/./*|*\\*) echo "OEM $label asset path is invalid: $ref" >&2; return 1 ;;
  esac
  source_path=$(readlink -f "$source_root/$ref") || {
    echo "OEM $label asset is unavailable: $ref" >&2
    return 1
  }
  resolved_root=$(readlink -f "$source_root")
  case "$source_path" in
    "$resolved_root"/assets/*) ;;
    *) echo "OEM $label asset escapes its package: $ref" >&2; return 1 ;;
  esac
  size=$(wc -c < "$source_path" | tr -d ' ')
  [ "$size" -gt 0 ] && [ "$size" -le "$maximum_bytes" ] || {
    echo "OEM $label asset exceeds its size limit: $ref" >&2
    return 1
  }
  destination="$runtime_root/$ref"
  mkdir -p "$(dirname "$destination")"
  cp "$source_path" "$destination"
}

deployment_materialize_oem() {
  source_config=$1
  runtime_root=$2
  domain=$3

  deployment_validate_oem "$source_config"
  source_root=$(CDPATH= cd -- "$(dirname -- "$source_config")" && pwd)
  brand_icon=$(jq -r '.assets.brandIcon // empty' "$source_config")
  favicon=$(jq -r '.assets.favicon // empty' "$source_config")
  desktop_branding_feature=$(jq -r '.assets.desktopBrandingFeature // empty' "$source_config")
  mobile_branding_feature=$(jq -r '.assets.mobileBrandingFeature // empty' "$source_config")

  rm -rf "$runtime_root"
  mkdir -p "$runtime_root"
  deployment_copy_oem_asset "$source_root" "$runtime_root" "$brand_icon" brand-icon
  deployment_copy_oem_asset "$source_root" "$runtime_root" "$favicon" favicon
  deployment_copy_oem_asset "$source_root" "$runtime_root" "$desktop_branding_feature" desktop-branding-feature 2097152
  deployment_copy_oem_asset "$source_root" "$runtime_root" "$mobile_branding_feature" mobile-branding-feature 2097152
  jq --arg domain "$domain" '.access.baseDomain = $domain' "$source_config" > "$runtime_root/oem.json"
  chmod -R go-w "$runtime_root"
}
