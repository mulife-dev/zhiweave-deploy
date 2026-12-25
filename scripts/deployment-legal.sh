#!/bin/sh

# Source files are deployment inputs. Only the two fixed public Markdown files
# are published into magicFile's existing shared file tree. No file API or
# authentication rule is changed, and all unrelated uploaded data is preserved.
deployment_materialize_legal_documents() (
  legal_source_root=$1
  legal_runtime_env=$2
  [ -f "$legal_runtime_env" ] || { echo 'core runtime environment is unavailable for legal documents' >&2; exit 1; }
  legal_data_root=$(sed -n 's/^DATA_PATH=//p' "$legal_runtime_env" | tail -n 1)
  case "$legal_data_root" in
    ''|/|//|*[![:print:]]*) echo 'legal document data root is invalid' >&2; exit 1 ;;
    /*) ;;
    *) echo 'legal document data root must be absolute' >&2; exit 1 ;;
  esac
  for legal_name in privacy.md terms.md; do
    legal_source="$legal_source_root/$legal_name"
    [ -f "$legal_source" ] && [ ! -L "$legal_source" ] && [ -s "$legal_source" ] || {
      echo "required legal document is unavailable: $legal_name" >&2; exit 1;
    }
    [ "$(wc -c < "$legal_source")" -le 262144 ] || { echo "legal document exceeds 256 KiB: $legal_name" >&2; exit 1; }
  done
  legal_target="$legal_data_root"
  # Reject redirected runtime folders before creating or overwriting anything.
  for legal_part in magicFile static share platform legal; do
    [ ! -L "$legal_target" ] || { echo 'legal document target cannot be a symlink' >&2; exit 1; }
    legal_target="$legal_target/$legal_part"
  done
  [ ! -L "$legal_target" ] || { echo 'legal document target cannot be a symlink' >&2; exit 1; }
  mkdir -p "$legal_target"
  for legal_name in privacy.md terms.md; do
    [ ! -L "$legal_target/$legal_name" ] && [ ! -d "$legal_target/$legal_name" ] || {
      echo "legal document target is not a regular file: $legal_name" >&2; exit 1;
    }
  done
  legal_temp=
  trap '[ -z "$legal_temp" ] || rm -f "$legal_temp"' EXIT HUP INT TERM
  for legal_name in privacy.md terms.md; do
    legal_temp=$(mktemp "$legal_target/.publish.XXXXXX")
    cp "$legal_source_root/$legal_name" "$legal_temp"
    chmod 644 "$legal_temp"
    mv -f "$legal_temp" "$legal_target/$legal_name"
    legal_temp=
  done
)
