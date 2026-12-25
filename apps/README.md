# 业务应用目录说明

`apps/` 用于存放平台扩展应用的静态交付输入以及运行期生成目录：

```text
apps/
├── releases/<application>/<version>/            # 不可变应用发行包输入
├── deployments/<application>/                   # 应用部署声明
├── config/<namespace>/<applicationUUID>/        # 运行期生成配置（不入库）
├── compose/<namespace>/<applicationUUID>/       # 运行期生成编排（不入库）
├── data/<namespace>/<applicationUUID>/          # 持久化卷数据（不入库）
├── log/<namespace>/<applicationUUID>/           # 运行日志（不入库）
├── temp/<namespace>/<applicationUUID>/          # 运行临时目录（不入库）
└── runtime/<namespace>/<applicationUUID>/       # 锁、回执与凭据状态（不入库）
```

## 约束说明

- `config/`、`compose/`、`data/`、`instances/`、`log/`、`runtime/` 与 `temp/` 均由平台生命周期脚本和运行时管理，默认被 `.gitignore` 排除，也不会进入离线发行包。
- 请勿在运行期目录中手动存放临时调试文件、报告或修改回执/凭据文件。
- 可导入的官方模型应用包与原生应用接入脚手架请前往 [zhiweave-examples](https://github.com/mulife-dev/zhiweave-examples) 获取。
