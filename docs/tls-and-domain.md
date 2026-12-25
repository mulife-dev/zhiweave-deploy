# 域名与 TLS 证书配置

## 1. 域名覆盖优先级

初始化时按以下顺序确定平台基础域名（用于 `panel.<base-domain>`、`apm.<base-domain>` 及租户子域名 `<tenant>.<base-domain>`）：

1. 命令行参数 `--domain example.com`
2. 环境变量 `DOMAIN=example.com`
3. OEM 配置 `access.baseDomain`

## 2. 证书模式

### 2.1 `TLS_MODE=acme.sh`（默认，DNS 验证通配符证书）

适用于具备 DNS API 凭据的公网域名，支持同时覆盖根域名与 `*.<base-domain>` 通配符域名：

```sh
ACME_DNS_PROVIDER=dns_cf \
ACME_ACCOUNT_EMAIL=ops@example.com \
ACME_SH_BIN=/path/to/acme.sh \
./initialize.sh --domain example.com
```

请在当前环境导出所选 DNS 插件要求的 API 凭据。可通过 `ACME_SERVER` 覆盖默认 CA（默认为 `letsencrypt`）。证书续期钩子会触发 Traefik 重载，使新证书生效。

### 2.2 `TLS_MODE=files`（自定义证书文件）

适用于由企业 CA 或外部流程统一签发证书的场景：

```sh
TLS_MODE=files \
TLS_CERT_FILE=/path/to/fullchain.pem \
TLS_KEY_FILE=/path/to/privkey.pem \
TLS_CA_FILE=/path/to/ca-chain.pem \
./initialize.sh --domain example.internal
```

如需在不重新初始化的情况下更新证书文件，可使用 `scripts/reload-traefik-tls.sh` 重载入口证书。

### 2.3 `TLS_MODE=traefik`（TLS-ALPN 自动签发）

适用于公网 443 端口直通、无 DNS API 凭据的场景（按具体主机名单独签发）：

```sh
TLS_MODE=traefik \
ACME_ACCOUNT_EMAIL=ops@example.com \
TRAEFIK_ACME_STORAGE_FILE=/path/to/acme.json \
./initialize.sh --domain example.com
```

其中 `TRAEFIK_ACME_STORAGE_FILE` 为可选项，用于首次导入既有 ACME 状态文件；运行期状态保存在受限目录 `services/secret/tls/acme/acme.json`。

## 3. HTTPS 路径编码规则

入口 Traefik 默认仅放行 `#`、`?`、`%` 三类编码字符；编码斜杠（`/`）、反斜杠（`\`）和空字节仍被严格拒绝，以防止路径穿越风险。

## 4. 安全提醒

证书私钥、ACME 账户状态与运行秘密全部存储在 `services/secret/tls/`（权限受限且不纳入 Git 与离线发行包）。制作离线发行包转移至新环境后，请在新环境初始化时重新准备对应 TLS 证书。
