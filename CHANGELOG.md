# 版本变更记录

所有面向外部发布的正式版本变更均记录于此。

## Unreleased

- 建立织新平台对外正式部署仓库结构，提供生命周期入口脚本（`initialize.sh`、`start.sh`、`stop.sh`、`uninitialize.sh`、`reset.sh`、`backup.sh`、`restore.sh`、`load.sh`、`release.sh`）、运行期辅助脚本、`services/` 静态编排、配置模板与默认品牌资源及运维文档。
- 新增静态完整性、无秘密与公开合规 CI 校验（`.github/workflows/verify.yml`）。
- 待首个正式版本发布时冻结并附带完整 `services/images.lock.json` 与离线发行产物。
