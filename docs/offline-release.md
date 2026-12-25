# 离线发行包制作与交付

适用于无外网连接或需要精确锁定部署镜像摘要的隔离环境交付。

## 1. 在已初始化主机导出离线发行包

在已完成初始化并验证通过的主机上执行：

```sh
./release.sh
```

导出产物包含：

- 全部生命周期入口脚本与运行期辅助脚本；
- `services/` 静态编排、配置模板、当前生效 OEM 包、平台发行声明及全量镜像锁 `services/images.lock.json`；
- `apps/releases/` 与 `apps/deployments/`（如已配置静态应用交付输入）；
- `images/` 下全部必需容器镜像的 `.tar` 归档。

以下内容**绝不会**被打包进离线发行包：

- `services/.env`、数据库数据、运行日志、生成配置、运行秘密与 TLS 私钥；
- 已安装应用的运行期数据目录与本地临时文件；
- 文档目录 `docs/` 与任何测试/调试文件。

## 2. 在目标主机离线加载与初始化

将生成的离线压缩包传输至目标主机并解压后，进入解压目录执行：

```sh
./load.sh
./initialize.sh --domain example.internal
```

1. `./load.sh` 导入 `images/*.tar` 中的全部镜像，并严格校验本地镜像与 `services/images.lock.json` 中的摘要完全一致。
2. `./initialize.sh` 在目标环境重新生成独立的 `.env`、数据库凭据、运行秘密与 TLS 证书（参见 [域名与 TLS 证书配置](tls-and-domain.md)），并完成严格镜像摘要校验后启动服务。
3. 严禁跨环境复用旧主机的 `services/secret/` 或 `.env`。
