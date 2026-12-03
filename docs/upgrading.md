# 升级到 v2 主线

## 先区分三个版本

本次产品版本为 **2.5.0**；当前源码中的数据库 revision 为 **`v2_52`**，schema version 为 **`2.52`**。各端的 PATCH 版本可以不同，数据库 revision 独立编号，不能用来推断兼容性，见[版本号规则](versioning.md)。

`main` 现在承载 v2。本文所说的 **v1 / 旧主线** 指主线切换前的实现，源代码提交为 `6c47e419`，不再指当前 `main`。早期 [main-to-v2 文档](migrations/main-to-v2/README.md)保留作历史参考。

## 已经运行 v2 的部署

1. 记录当前镜像或提交、环境配置、客户端版本和数据库 revision。备份 PostgreSQL、文件存储及 Connector 配置；保留原镜像。
2. 在隔离环境演练迁移。所有旧 Server 和外部数据库写入进程都停止后，才执行生产迁移。
3. 使用准备部署的同一份源码或镜像执行迁移：

   ```bash
   cd server
   uv sync
   uv run python -m agent_server.infra.db.migrations current --verbose
   uv run python -m agent_server.infra.db.migrations upgrade
   uv run python -m agent_server.infra.db.migrations current --verbose
   ```

   以上命令使用该环境的 `AGENT_SERVER_DB_URL`。当前目标应为 `v2_52`；以后升级时，以待部署源码的 `CURRENT_SCHEMA_REVISION` 为准。v2_47 新增 `timeline_items.parent_item_id` 并从既有 payload 回填；滚动升级期间由旧进程写入的行可能暂时保持 NULL，直到该行下次被新进程更新时自动补齐，因此新客户端启用主时间线窗口参数前，应先确保所有 Server 实例已升级。v2_48 新增 `timeline_items.kind`、`payload_bytes`、`stub_json`、`stub_version` 四列并从既有 payload 回填；滚动升级期间由旧进程写入的行这些列可能暂时为 NULL（读侧会回退到完整 payload），而旧进程更新既有行时不会刷新这四列，读侧可能短时读到上一版本的摘要，直到该行被新进程重写。因此新客户端启用 `deferActivity` 前应先确保所有 Server 实例已升级（单实例部署重启即完成）。v2_49 把 v2_48 回填出来的 v1 摘要按当前 builder 重建成 v2（保留 `truncated` / `readMetadata`）；读侧只认 v2，所以升级前这些旧行仍在发全文。该迁移只改 `stub_json` / `stub_version`，不动 `payload_json` / `kind` / `payload_bytes`，可重跑；解析失败的 payload 会标记 v2 + NULL 摘要（回退全文）。v2_50 新增可空的 `sessions.latest_turn_id`，不回填：新 Server 只接受带 `turnEndContract: 1` 的 Connector 的 `session.turnEnded` live id，或 `timeline.sync` 的 `lastTurnId`。旧 Connector 不带该标志，字段保持为空，新客户端回退原有的运行状态判据；因此要启用 durable 封口，Server 与 Connector 应同批升级（客户端可以独立更新）。旧 Server 会忽略该列。v2_51 新增 MCP 能力相关表（`mcp_resources`、`mcp_grants`、令牌、审计和 Wiki 库表），并给 `oauth_clients` 加第三方 MCP 客户端所需的列；新列都可空或带默认值，滚动升级期间既有第一方客户端不受影响。v2_52 只新增部分索引 `idx_timeline_items_session_turn_boundary`（`session_id, type, order_seq`，只含顶层的回合起止行和用户消息行），用 `CREATE INDEX CONCURRENTLY` 建，不锁表、不改数据，供 `pageBy=turn` 按回合分页读取；旧客户端仍走原有按行读取，Server 的 `/health` 会在 `features` 里报告 `timeline.pageByTurn`。
4. 启动同一版本的 Server/Web，检查 `/api/v2/health/ready`，再恢复入口流量和 Connector。验证账号登录、设备连接、会话恢复、消息、审批、文件和终端。
5. 使用 [2.0.3 下载入口](../README.md#下载与入口)升级客户端。当前安装包没有可用的应用内下载地址，需手动分发。

Compose 的 `migrate-next` 会在新 Server 前执行迁移，但不会停止另一个 Compose 项目、旧容器或外部写入者。部署者需要先停止旧写入进程。不要把代码分支切换当成数据库迁移。

## 从 v1 部署升级

v1 数据导入只在 2.0.x 提供。仍在 v1 的部署要先检出 2.0.x 的源码，按该版本的本文档完成导入，再升级到 2.1.0。

## Redis 与备份

当前 Compose 使用 Redis AOF、`appendfsync everysec`、持久化卷和 `noeviction`。Redis 中存在尚未刷入 PostgreSQL 的 Timeline 数据，因此不能再按早期文档把它当成可随意清空的临时协调层。Redis ACL 还需要允许 `INFO server`。

AOF 每秒同步仍存在最后未同步区间的数据丢失窗口。完整的 Timeline 刷写与 revision lease 语义见 [Server README](../server/README.md)；部署前结合实际数据量安排维护窗口。

## 回滚

保留旧应用、数据库和文件存储的配套备份。若新版已写入，直接换回旧二进制不等于安全回滚；默认采用停止流量并恢复旧环境的方式。不要让旧版 Server 连接迁移后的数据库，也不要让不同 schema 预期的写入者同时运行。恢复旧备份会失去切换后的新数据，需先明确如何保留这些数据。

## 升级验收

- 目标 revision 与待部署源码一致，readiness 成功。
- PostgreSQL、文件存储、Connector 配置的备份和恢复已经演练。
- 实际使用的 Runtime 能发现、启动、恢复会话，并报告可用能力。
- 登录、设备连接、消息和审批、文件与终端在所用客户端可用。
- 原有账号的邮箱绑定与登录流程确认可用。
- 部署记录保留提交、镜像、安装包和验证结果，不包含凭据。

这是运维验收清单；源码主线合并和安装包发布并不证明某个生产实例已经完成上述迁移。
