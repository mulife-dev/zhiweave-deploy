#!/bin/sh

# Materialize the environment-owned certificate used by every Traefik TLS
# router. local.vpc gets a local CA. Public domains default to acme.sh with a
# DNS challenge so both the apex and wildcard host are covered.
deployment_materialize_tls() {
  tls_domain=$1
  tls_root=$2
  tls_reload_command=$3
  mkdir -p "$tls_root/acme"
  chmod 700 "$tls_root" "$tls_root/acme"

  tls_mode=${TLS_MODE:-}
  if [ -z "$tls_mode" ]; then
    if [ -f "$tls_root/traefik-acme.toml" ]; then
      tls_mode=traefik
    elif [ "$tls_domain" = local.vpc ]; then
      tls_mode=local-ca
    else
      tls_mode=acme.sh
    fi
  fi

  if [ "$tls_mode" = traefik ]; then
    traefik_acme_email=${ACME_ACCOUNT_EMAIL:-}
    if [ -z "$traefik_acme_email" ] && [ -f "$tls_root/traefik-acme.toml" ]; then
      traefik_acme_email=$(sed -n 's/^email = "\(.*\)"$/\1/p' "$tls_root/traefik-acme.toml" | tail -n 1)
    fi
    case "$traefik_acme_email" in
      ''|*[!A-Za-z0-9_.@+-]*) echo 'ACME_ACCOUNT_EMAIL must be an email address for Traefik ACME' >&2; return 1 ;;
      *@*) ;;
      *) echo 'ACME_ACCOUNT_EMAIL must be an email address for Traefik ACME' >&2; return 1 ;;
    esac
    [ ! -L "$tls_root/acme/acme.json" ] || { echo 'Traefik ACME storage must not be a symlink' >&2; return 1; }
    if [ ! -e "$tls_root/acme/acme.json" ]; then
      if [ -n "${TRAEFIK_ACME_STORAGE_FILE:-}" ]; then
        [ -f "$TRAEFIK_ACME_STORAGE_FILE" ] && [ ! -L "$TRAEFIK_ACME_STORAGE_FILE" ] || {
          echo 'TRAEFIK_ACME_STORAGE_FILE must name a regular ACME state file' >&2; return 1;
        }
        (umask 077; cp "$TRAEFIK_ACME_STORAGE_FILE" "$tls_root/acme/acme.json")
      else
        (umask 077; printf '{}\n' > "$tls_root/acme/acme.json")
      fi
    fi
    chmod 600 "$tls_root/acme/acme.json"
    jq -e 'type == "object"' "$tls_root/acme/acme.json" >/dev/null || {
      echo 'Traefik ACME storage must contain a JSON object' >&2; return 1;
    }
    cat > "$tls_root/traefik-acme.toml" <<EOF
[entryPoints.https.http.tls]
certResolver = "mulife-vip"

[certificatesResolvers.mulife-vip.acme]
email = "$traefik_acme_email"
storage = "/etc/traefik/acme/acme.json"

[certificatesResolvers.mulife-vip.acme.tlsChallenge]
EOF
    chmod 600 "$tls_root/traefik-acme.toml"
    return 0
  elif [ "$tls_mode" = files ]; then
    [ -f "${TLS_CERT_FILE:-}" ] && [ -f "${TLS_KEY_FILE:-}" ] && [ -f "${TLS_CA_FILE:-}" ] || {
      echo 'TLS_CERT_FILE, TLS_KEY_FILE and TLS_CA_FILE must all name readable files' >&2
      return 1
    }
    cp "$TLS_CERT_FILE" "$tls_root/tls.crt"
    cp "$TLS_KEY_FILE" "$tls_root/tls.key"
    cp "$TLS_CA_FILE" "$tls_root/ca.crt"
  elif [ "$tls_mode" = local-ca ] && [ "$tls_domain" != local.vpc ]; then
    echo 'TLS_MODE=local-ca is restricted to the local.vpc development domain' >&2
    return 1
  elif [ "$tls_mode" = local-ca ] && deployment_validate_tls_files "$tls_domain" "$tls_root" >/dev/null 2>&1; then
    rm -f "$tls_root/traefik-acme.toml"
    return 0
  elif [ "$tls_mode" = local-ca ]; then
    tls_work=$(mktemp -d)
    openssl req -x509 -newkey rsa:3072 -nodes -days 397 \
      -subj '/CN=magicPlatform local development CA' \
      -keyout "$tls_work/ca.key" -out "$tls_root/ca.crt" >/dev/null 2>&1
    openssl req -newkey rsa:3072 -nodes -subj "/CN=*.$tls_domain" \
      -keyout "$tls_root/tls.key" -out "$tls_work/tls.csr" >/dev/null 2>&1
    openssl x509 -req -days 397 -sha256 -in "$tls_work/tls.csr" \
      -CA "$tls_root/ca.crt" -CAkey "$tls_work/ca.key" -CAserial "$tls_work/ca.srl" -CAcreateserial \
      -extfile /dev/stdin -out "$tls_root/tls.crt" <<EOF
subjectAltName=DNS:$tls_domain,DNS:*.$tls_domain
basicConstraints=critical,CA:FALSE
keyUsage=critical,digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth
EOF
    rm -f "$tls_work/ca.key" "$tls_work/ca.srl" "$tls_work/tls.csr"
    rmdir "$tls_work"
  elif [ "$tls_mode" = acme.sh ]; then
    [ -n "${ACME_DNS_PROVIDER:-}" ] || {
      echo 'ACME_DNS_PROVIDER is required for production wildcard certificate issuance' >&2
      return 1
    }
    acme_bin=${ACME_SH_BIN:-}
    if [ -z "$acme_bin" ]; then
      acme_bin=$(command -v acme.sh || true)
    fi
    [ -x "$acme_bin" ] || {
      echo 'acme.sh is required; install it or set ACME_SH_BIN' >&2
      return 1
    }
    [ -x "$tls_reload_command" ] || {
      echo "Traefik TLS reload command is not executable: $tls_reload_command" >&2
      return 1
    }
    acme_server=${ACME_SERVER:-letsencrypt}
    if [ -n "${ACME_ACCOUNT_EMAIL:-}" ]; then
      "$acme_bin" --register-account --server "$acme_server" -m "$ACME_ACCOUNT_EMAIL"
    fi
    issue_status=0
    "$acme_bin" --issue --server "$acme_server" --dns "$ACME_DNS_PROVIDER" \
      --keylength 3072 -d "$tls_domain" -d "*.$tls_domain" || issue_status=$?
    [ "$issue_status" -eq 0 ] || [ "$issue_status" -eq 2 ] || return "$issue_status"
    "$acme_bin" --install-cert -d "$tls_domain" \
      --key-file "$tls_root/tls.key" \
      --fullchain-file "$tls_root/tls.crt" \
      --ca-file "$tls_root/ca.crt" \
      --reloadcmd "'$tls_reload_command'"
  else
    echo "unsupported TLS_MODE: $tls_mode" >&2
    return 1
  fi

  chmod 644 "$tls_root/tls.crt" "$tls_root/ca.crt"
  chmod 600 "$tls_root/tls.key"
  deployment_validate_tls_files "$tls_domain" "$tls_root" || return 1
  rm -f "$tls_root/traefik-acme.toml"
}

deployment_validate_tls() {
  if [ -f "$2/traefik-acme.toml" ]; then
    [ -f "$2/acme/acme.json" ] && [ ! -L "$2/acme/acme.json" ] &&
      [ "$(stat -c '%a' "$2/acme/acme.json")" = 600 ] &&
      jq -e 'type == "object"' "$2/acme/acme.json" >/dev/null || {
        echo 'Traefik ACME storage is unavailable, invalid or not private' >&2; return 1;
      }
    return 0
  fi
  deployment_validate_tls_files "$@"
}

deployment_validate_tls_files() {
  tls_domain=$1
  tls_root=$2
  [ -f "$tls_root/tls.crt" ] && [ -f "$tls_root/tls.key" ] && [ -f "$tls_root/ca.crt" ] || {
    echo "TLS delivery is incomplete under $tls_root" >&2
    return 1
  }
  openssl x509 -in "$tls_root/tls.crt" -noout -checkhost "panel.$tls_domain" >/dev/null 2>&1 || {
    echo "TLS certificate does not cover panel.$tls_domain" >&2
    return 1
  }
  openssl x509 -in "$tls_root/tls.crt" -noout -checkhost "$tls_domain" >/dev/null 2>&1 || {
    echo "TLS certificate does not cover $tls_domain" >&2
    return 1
  }
  openssl x509 -in "$tls_root/tls.crt" -noout -checkend 86400 >/dev/null 2>&1 || {
    echo 'TLS certificate is expired or expires within 24 hours' >&2
    return 1
  }
  openssl verify -partial_chain -CAfile "$tls_root/ca.crt" "$tls_root/tls.crt" >/dev/null 2>&1 || {
    echo 'TLS certificate cannot be verified with the delivered CA chain' >&2
    return 1
  }
  cert_public=$(openssl x509 -in "$tls_root/tls.crt" -pubkey -noout | openssl pkey -pubin -outform DER 2>/dev/null | openssl sha256)
  key_public=$(openssl pkey -in "$tls_root/tls.key" -pubout -outform DER 2>/dev/null | openssl sha256)
  [ "$cert_public" = "$key_public" ] || {
    echo 'TLS certificate and private key do not match' >&2
    return 1
  }
}
