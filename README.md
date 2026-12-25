# 织新平台部署仓库（zhiweave-deploy）

本仓库提供 **织新 ZhiWeave（织新平台）** 的正式部署脚本、静态服务编排、OEM 配置模板与对外运维文档。

- **官方网站**：[https://www.muidea.com/](https://www.muidea.com/)
- **帮助中心**：[https://www.muidea.com/docs/](https://www.muidea.com/docs/)
- **官方示例仓库**：[zhiweave-examples](https://github.com/mulife-dev/zhiweave-examples)（模型应用包、原生应用最小接入脚手架、多语言 API 调用示例）

## 运行环境要求

- Linux 主机，已安装 Docker 与 Docker Compose 插件（`docker compose version`）
- 基础命令行工具：`openssl`、`jq`、`readlink`、`curl`、`flock`
- Python 3.9 或更高版本（Python 3.9 / 3.10 需安装 `scripts/requirements.txt` 中的 TOML 解析依赖）
- 建议使用具备 Docker 权限的普通部署账号执行所有脚本，不要通过 `sudo` 直接运行

```sh
python3 -m pip install -r scripts/requirements.txt
```

## 目录结构

```text
zhiweave-deploy/
├── initialize.sh          # 首次初始化（环境、秘密、TLS、数据库 Schema、启动核心服务）
├── start.sh               # 启动已完成初始化的平台与受管应用
├── stop.sh                # 停止运行中的容器并保留数据与配置
├── uninitialize.sh        # 清理容器与网络（默认保留数据）
├── reset.sh               # 销毁运行数据并按当前有效配置重新初始化
├── backup.sh              # 停机快照备份
├── restore.sh             # 停机同根路径恢复
├── load.sh                # 导入离线发行包中的容器镜像并校验镜像锁
├── release.sh             # 基于已初始化实例导出离线发行包
├── scripts/               # 运行期生命周期辅助脚本
├── services/
│   ├── compose/           # 核心服务、入口与可选 APM 编排
│   ├── config/            # 静态配置模板
│   ├── oem/               # 默认品牌 OEM 配置与素材
│   ├── platform/          # 平台静态发布与部署声明
│   ├── .env.example       # 环境变量模板
│   └── runtime.env.example
├── apps/                  # 业务应用扩展与运行目录说明
└── docs/                  # 对外运维与部署手册
```

## 正式发布与镜像锁说明

> 正式生产部署请从本仓库 **Releases** 下载配套的正式发行包与冻结版 `services/images.lock.json`，并在目标环境执行镜像锁严格校验。当前 `master` 主干提供正式部署脚本与静态配置模板，待首个正式版本 Tag 发布时同步锁定完整 `services/images.lock.json` 镜像摘要。

## 快速开始（离线发行包）

在目标主机解压正式离线发行包后，依次执行：

```sh
./load.sh
./initialize.sh --domain example.com
```

非默认域名场景需按证书方式传入 TLS 参数（详见 [域名与 TLS 配置](docs/tls-and-domain.md)）。

## 日常运维入口

```sh
./start.sh                                       # 启动平台核心服务
ENABLE_APM=true ./start.sh                       # 同时启动监控栈（Prometheus / Grafana 等）
./stop.sh                                        # 停止所有平台容器
./uninitialize.sh                                # 卸载容器与网络，保留持久化数据
./backup.sh --output /secure-backups/platform.tar.gz
./restore.sh --archive /secure-backups/platform.tar.gz --replace
./release.sh                                     # 生成离线发行包
```

> 提醒：`./reset.sh` 会清空持久化数据与运行密钥，执行前请务必完成停机备份。

## 文档导航

- [文档总索引](docs/README.md)
- [首次部署与日常启停指南](docs/deployment-guide.md)
- [域名与 TLS 证书配置](docs/tls-and-domain.md)
- [OEM 品牌定制](docs/oem-customization.md)
- [停机备份与恢复](docs/backup-and-restore.md)
- [离线发行包制作与交付](docs/offline-release.md)
- [业务应用目录说明](apps/README.md)
- [版本变更记录](CHANGELOG.md)

## 应用扩展与官方示例

- **模型应用与接入示例**：前往 [zhiweave-examples](https://github.com/mulife-dev/zhiweave-examples) 下载开箱即用的模型应用 ZIP、原生应用 PKCE SSO 脚手架与多语言 API Key 调用示例。
- **官方原生应用**：如 DataHub 数据集成与 License 授权中心等独立原生应用，请在对应官方 Release 获取 `.zip` 扩展包并通过管理台向导安装。

## 许可证

本仓库采用 [MIT License](LICENSE)。
