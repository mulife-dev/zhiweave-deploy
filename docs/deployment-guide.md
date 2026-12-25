# 首次部署与日常启停指南

## 1. 环境准备

1. 安装 Docker Engine 及 Docker Compose 插件（`docker compose version`）。
2. 安装依赖命令：`openssl`、`jq`、`readlink`、`curl`、`flock`。
3. 准备 Python 3.9+，并在 Python 3.9 / 3.10 环境执行：

```sh
python3 -m pip install -r scripts/requirements.txt
```

4. 使用拥有 Docker 执行权限的普通用户作为部署属主，不要直接以 `sudo` 运行生命周期脚本。若通过 `sudo` 误触发初始化，脚本会在创建运行文件前切回原调用用户。
5. 配置 DNS 或主机记录，使 `panel.<base-domain>` 与（可选）`apm.<base-domain>` 指向当前部署主机。

## 2. 核心服务组成

平台默认启动以下核心服务：

- PostgreSQL（数据持久化）
- 基础模型与数据执行服务
- 身份与权限认证服务（CAS）
- 文件服务
- 管理台与 API 网关服务
- Web 门户前端
- Traefik（HTTPS 入口网关）

监控栈（Prometheus、Grafana、Node Exporter、cAdvisor、Postgres Exporter）为可选组件，可通过 `ENABLE_APM=true` 开启。

## 3. 首次初始化

从正式发行包解压后，请先导入镜像并校验 `services/images.lock.json`：

```sh
./load.sh
./initialize.sh --domain example.com
```

如使用第三方签发的 TLS 证书，请同时传入 `TLS_MODE=files` 与证书文件路径（详见 [域名与 TLS 证书配置](tls-and-domain.md)）。

初始化过程会：

- 生成部署级 `.env`、运行目录、基础凭据与服务密钥；
- 启动 PostgreSQL 并验证连接及基础 Schema 权限；
- 校验并初始化平台声明与入口路由；
- 启动核心平台服务并执行就绪检查。

默认初始管理员密码保存在受限权限文件 `services/secret/cas/bootstrap-admin-password`（权限 `0600`）中，请妥善保管并尽快修改密码，严禁提交到版本控制或随模板复制。

## 4. 常用环境变量

无需直接编辑静态模板，可通过环境变量覆盖常用参数：

| 变量 | 说明 |
| --- | --- |
| `DOMAIN` | 部署基础域名（`--domain` 参数优先级高于该变量） |
| `SERVICES_NETWORK` | Docker 桥接网络名称 |
| `ENABLE_APM` | 设为 `true` 时同时启动监控栈 |
| `TLS_MODE` | 证书模式：`acme.sh`、`files` 或 `traefik` |

## 5. 日常启停、卸载与重置

```sh
./start.sh                 # 恢复并启动已完成初始化的服务
ENABLE_APM=true ./start.sh # 同时启动监控栈
./stop.sh                  # 停止容器，保留数据、配置与凭据
./uninitialize.sh          # 卸载容器与网络，默认保留数据
./reset.sh                 # 销毁运行数据并重新初始化（高危）
```

- `start.sh` 仅恢复已准备好的运行状态，不会重新生成凭据或修改 Schema。
- 执行 `reset.sh` 前请务必先执行 [停机备份](backup-and-restore.md)。
- 对外正式部署环境不提供就地跨版本强行升级脚本；版本变更须按正式发行说明与停机备份流程执行。
