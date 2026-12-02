# Wiki MCP 对外开放方案（M3）

> 状态：方案草案（2026-12-02），待 pp 确认后实施。
> 对应总方案：`docs/wiki-plan.md` §M3「对外开放」。
> 已定决策（pp，2026-12-02）：**客户端不做全文搜索，MCP 做**；按成熟产品标准交付，不用「最小可用」砍范围。

---

## 1. 问题定义

Wiki 的库是 connector 主机上的 markdown 目录，iOS 端可浏览/编辑，AA 自己的 agent 能直接读写文件。外部 AI（ChatGPT、Claude、Grok、豆包、Cursor、Codex 等）目前无法访问。

要解决的是：**让外部 AI 通过标准 MCP 安全地发现库、全文搜索、读取、写入和管理附件**，并且权限、审计、冲突、可观测、错误处理都达到可交付给陌生用户的标准。

解决后：

- 用户在外部 AI 里完成一次授权，就能让它搜索/读取/写入指定 Wiki 库；
- 用户能随时看到哪个 AI 客户端在什么时候读了/写了哪个库的哪个文件，并能一键撤销；
- 搜索由 MCP 提供，客户端（iOS）不新增搜索 UI；
- 内容默认不离开 connector 主机，server 只做协议、鉴权、审计和转发。

---

## 2. 不做什么

- **不在 iOS/客户端做全文搜索 UI**（pp 2026-12-02 明确）。
- 不做系统提示词注入；外部 AI 通过工具描述和用户指令使用 Wiki。
- 不把 Wiki 正文上传到云端做索引；搜索索引在 connector 本地。
- 不暴露 connector 的 shell / terminal / 任意文件能力，只暴露 Wiki 语义工具。
- 不做多人协同编辑；写入走现有 `baseHash` 冲突模型。
- 不引入第二份文件真源：索引是派生数据，可随时重建；文件仍是唯一真源。
- v1 不开放「关于我」等敏感库给外部 MCP；需要 `persona:read` + 用户显式授权，默认拒绝。

---

## 3. 协议基线（MCP 2026-07-28）

已核对官方规范（2026-12-02）：

- 规范版本：**2026-07-28**（上一版 2025-11-25）
  - https://modelcontextprotocol.io/specification/2026-07-28/changelog
  - https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization

关键变化（直接影响实现）：

1. **无状态、无会话**：移除 `initialize` 握手与 `Mcp-Session-Id`；每个请求在 `_meta` 里带
   `io.modelcontextprotocol/protocolVersion`、`clientCapabilities`、`clientInfo`。
2. **必须实现 `server/discover`**：返回支持的协议版本、能力和身份；版本不匹配返回
   `UnsupportedProtocolVersionError`。
3. **Streamable HTTP 头**：POST 必须带 `Mcp-Method`、`Mcp-Name`（工具名），以及
   `MCP-Protocol-Version`；网关/反代必须放行这些头。
4. **结果带 `resultType`**：普通结果 `"complete"`；需要多轮输入时 `"input_required"`（MRTR）。
5. **移除 SSE 断线续传**（无 `Last-Event-ID`）：断流即丢请求，客户端用新 request id 重发。
6. **变更通知**：用 `subscriptions/listen` 的长连接 POST 响应流，替代旧 GET 端点和
   `resources/subscribe`。
7. **授权**：OAuth 2.1；MCP server 必须实现 Protected Resource Metadata（RFC 9728）；
   客户端必须用 `resource` 参数（RFC 8707）；CIMD（Client ID Metadata Documents）优先，
   Dynamic Client Registration 保留兼容但已弃用；Bearer token 每请求携带，不得放 query。

**客户端兼容策略（目标：所有热门客户端）**：服务端覆盖 **3 传输 × 4 鉴权模式 × 双协议时代**，
且只依赖 tools：

- 传输：Streamable HTTP（主）+ legacy HTTP+SSE + stdio 包；
- 鉴权：OAuth 2.1（DCR / CIMD / 预注册 client_id+secret）+ Bearer PAT / 自定义 header；
- 协议：2026-07-28 主 + 2025-era（官方 Python SDK 2.x 双时代）；
- 不要求客户端支持 resources / prompts / elicitation / MCP Apps / Tasks；写操作确认交给客户端
  自身的工具审批；
- ChatGPT 额外硬要求 refresh token + discovery 广告 `offline_access`。

客户端矩阵、限制和 Tier 1/2/3 验收清单见
[`docs/wiki-mcp-client-compat.md`](wiki-mcp-client-compat.md)。

---

## 4. 候选方案与取舍

### 4.1 MCP 进程形态

- **A（选）：挂在现有 server（FastAPI）里**。同进程/同容器，复用账号、OAuth、connector RPC；
  不新增常驻进程、端口和 systemd unit。MCP 流量与现有 API 共享进程，用限流隔离。
- B：独立 MCP 服务/容器。隔离更好，但多一套部署、鉴权、会话与发布流程；当前规模不值得。

取舍：选 A；MCP 逻辑放独立 `services/wiki_mcp.py`，未来要拆时只换传输层。

### 4.2 全文搜索索引位置

- **A（选）：connector 端 SQLite FTS5 索引**。
  - 正文留在 connector 主机，隐私最好；server 只收查询与结果片段。
  - 索引派生于文件，可重建；文件仍是唯一真源。
  - 已实测 connector venv 的 SQLite 3.45.1 支持 FTS5 与 `trigram` tokenizer。
  - 中文分词用「预分词列（jieba）+ trigram 列」双列；1–2 字短查询走 LIKE 兜底。
- B：server 端 Postgres 索引。跨设备快，但正文复制到云端，隐私差、双份真源、同步复杂。
- C：每次搜索 walk + 读文件。实现最简单，但 O(N) I/O，大库不可用。

取舍：选 A。若未来做「跨设备搜索」，B 作为显式同意的可选能力，不默认开。

### 4.3 鉴权

- **A（选）：OAuth 2.1，扩展现有 `agent_server/api/oauth.py`**。server 已有
  `/.well-known/oauth-authorization-server`、`/oauth/authorize`、`/oauth/token`、PKCE S256、
  `oauth_clients` 表和客户端管理。MCP 需要补：Protected Resource Metadata、scope、
  refresh/revoke、CIMD、按库授权、审计。
- B：静态 bearer token。简单，但无法区分客户端、无法细粒度授权和撤销。

取舍：选 A；同时保留 scoped PAT 给 CLI/stdio 场景（不作为主路径）。

### 4.4 库发现

- **A（选）：服务端库注册表**。表 `wiki_vaults`（user、connector、root、名称、敏感标记）。
  iOS 创建/选择库时上报；MCP 列表和授权页都以它为准。
- B：每次调用让 AI 传 `connectorId + root`。零迁移，但易错、无法授权、体验差。

取舍：选 A。这是 `docs/wiki-plan.md` M2 里「服务端库注册表」的一部分，MCP 依赖它。

### 4.5 协议版本

见 §3：2026-07-28 主实现 + 按实测决定 2025-11-25 兼容层。

### 4.6 命名与身份

- MCP server 显示名：**Wiki Anywhere**（外部客户端连接列表、授权页显示）。
- `serverInfo.name` / 服务标识：`wiki-anywhere`。
- 协议地址：`https://<domain>/api/v2/mcp/wiki`（从第一天就按能力分命名空间；
  canonical resource URI 同此）。
- stdio 包：`wiki-anywhere-mcp`（发布前确认 npm 名称可用）。
- 理由：和「Agents Anywhere」同构（X Anywhere），短、好记；直接表明数据范围是 Wiki，
  授权页更清楚；不用某个库的名字（SecondBrain 是用户的库，不是产品名）。

### 4.7 与 iCtrl / 未来外部 MCP 的关系

iCtrl 的「远程 MCP（复制 URL 给外部 AI）」是 v1.1（见 `docs/phone-control-v1.md` §2），
届时会是一个独立的能力 server。架构定为：**一个品牌 + 每个能力一个 MCP resource server**，
不做成一个大的 umbrella server。

- **独立 endpoint / audience**：`/api/v2/mcp/wiki`，未来 `/api/v2/mcp/phone`；token 按
  RFC 8707 绑定单个 resource，跨 resource 不可复用。
- **独立 scope / 授权**：用户可以只授权 Wiki、不授权手机；手机控制是高危能力，不与 Wiki
  共用 token 或 grant。
- **共用基础设施**：同一个 OAuth authorization server、同一个「MCP 资源授权」页、
  同一套管理/审计页。授权页按**资源注册表**渲染（名称、说明、scope、风险级别），
  不是写死 Wiki 的页面。
- **新增能力 = 配置**：以后接 iCtrl，只是注册一个新 resource + scopes + 工具面，
  授权页和管理页不改代码。这就是为什么现在不叫「Agents Anywhere 大而全」——名字和
  授权层都不会因为多一个能力而重做。
- **命名**：保持 X Anywhere 家族（Wiki Anywhere；手机侧名字等 v1.1 立项时定），
  每个 server 的名字只描述自己的能力。

---

## 5. 架构

```
外部 AI 客户端（ChatGPT / Claude / Cursor / Codex / ...）
        │  Streamable HTTP（MCP 2026-07-28）+ OAuth Bearer
        ▼
server（现有 FastAPI 容器）
  ├─ /api/v2/mcp             MCP 端点（无状态、头路由）
  ├─ /.well-known/oauth-protected-resource
  ├─ oauth authorize/token/revoke（扩展现有）
  ├─ services/wiki_mcp.py    工具编排、scope 校验、限流、审计
  ├─ services/wiki_vaults.py 库注册表
  └─ connector RPC（现有 fs.*）
        │
        ▼
connector（本机常驻，无新进程）
  ├─ fs.walk / readText / writeFile / move / trash / restore / upload …
  ├─ fs.search              SQLite FTS5 索引（本地）
  └─ vault 目录（唯一真源）
```

- iOS：库注册表上报与敏感标记（M2 计划内），不新增搜索 UI。
- Web：MCP 授权页、token 管理、审计查看。

---

## 6. 工具面

所有工具：严格 JSON Schema、明确错误码、分页、大小上限、审计；结果同时给人类可读文本和结构化 JSON。

| 工具 | scope | 主要参数 | 说明 / 限制 |
|---|---|---|---|
| `wiki_list_vaults` | `wiki:read` | — | 只列已授权库；带名称、敏感标记 |
| `wiki_search` | `wiki:read` | `query`, `vault_id?`, `folder?`, `limit<=50`, `offset`, `snippet_chars<=300`, `mode=all/any/phrase` | 全文搜索；返回 path、title、snippet、score、mtime、sha256 |
| `wiki_list_dir` | `wiki:read` | `vault_id`, `path`, `limit`, `cursor` | 目录树分页 |
| `wiki_read_note` | `wiki:read` | `vault_id`, `path` | 正文 + sha256 + mtime；>1 MB 拒绝并提示 |
| `wiki_write_note` | `wiki:write` | `vault_id`, `path`, `content`, `base_hash` | **必须**带 base_hash；stale 返回 409 + 当前 hash |
| `wiki_append_note` | `wiki:write` | `vault_id`, `path`, `content`, `base_hash?` | 追加不重写全文；降低读改写丢更新 |
| `wiki_create_note` | `wiki:write` | `vault_id`, `path`, `content` | create-only，已存在则失败 |
| `wiki_move` | `wiki:write` | `vault_id`, `path`, `destination` | 文件/目录；不覆盖 |
| `wiki_trash` | `wiki:write` | `vault_id`, `path` | 移到 `.trash/<batch>/`，可恢复 |
| `wiki_restore` | `wiki:write` | `vault_id`, `trash_path`, `destination?` | 从回收站恢复 |
| `wiki_list_attachments` | `wiki:read` | `vault_id`, `folder?`, `limit` | 非 md 文件列表 |
| `wiki_read_attachment` | `wiki:read` | `vault_id`, `path`, `max_bytes<=10MB` | 返回内容或一次性下载 URL（复用现有 transfer） |

- 不提供任意 shell / 任意路径读取；所有 path 经 `resolve_path` 约束在库根内。
- `wiki_search` 是 MCP 专属能力；iOS 不调用、不展示。
- 可选（v1.1）：`wiki_backlinks` / `wiki_graph`，复用现有双链解析缓存。
- MCP resources（可选）：`wiki://vault/{id}/note/{path}`；v1 用工具即可，resources 作为兼容补充。

---

## 7. 搜索设计（MCP 专属）

### 7.1 索引

- 每个库一个 SQLite 文件：`<connector data dir>/wiki-index/<hash(connector_id, root)>.sqlite`
  （不进 vault、不被 walk 扫到、不算用户文件）。
- 表：
  - `files(path PK, title, mtime_ms, size, sha256, indexed_at)`
  - `fts_title`（FTS5，unicode61）
  - `fts_body_seg`（FTS5，unicode61，存 jieba 预分词结果）
  - `fts_body_tri`（FTS5，trigram，存原文，供中文子串/短词）
- 分词：拉丁文按 unicode61；中文用 jieba 预分词写入 `fts_body_seg`；`fts_body_tri`
  兜底 1–2 字查询与子串匹配。jieba 为新增依赖（MIT），只装 connector。

### 7.2 新鲜度

- 搜索前做一次 stat 遍历（跳过 `.trash`、隐藏目录、`node_modules`），按 `mtime+size`
  找出变化文件并增量重建；索引缺失/损坏则后台全量重建。
- 现有 watcher 活跃时，`fs.changed` 事件触发增量更新；watcher 不在时靠搜索前对账。
- 索引不是真源：任何不一致以文件为准；返回结果带 sha256/mtime，AI 读正文时再校验。

### 7.3 查询与限制

- 支持 AND / OR / phrase、按 folder 过滤、按库过滤；默认 AND。
- 返回：path、title、snippet（≤300 字，带高亮区间）、score、mtime、sha256。
- 上限：单次 `limit<=50`；单文件索引 ≤2 MB（超过只索引标题/路径，正文不索引并标记）；
  二进制跳过；索引构建限 CPU（单线程、低优先级）。
- 性能目标：1 万篇笔记、热索引，P95 < 500 ms（connector 本机）；首次建索引后台进行，
  可查询进度，不阻塞会话与 RPC。

---

## 8. 鉴权与授权

扩展现有 OAuth server（`agent_server/api/oauth.py`、`core/oauth_clients.py`、`oauth_clients` 表）：

- **发现**：新增 `/.well-known/oauth-protected-resource`（RFC 9728），指向现有
  `/.well-known/oauth-authorization-server`；`resource` 参数按 RFC 8707 校验。
- **客户端注册**：优先 CIMD（客户端 ID 是 HTTPS URL，server 拉取元数据并校验）；
  兼容 DCR（RFC 7591）；同时提供**预注册 client**（client_id + secret、固定 redirect URI），
  给 Cursor 静态、Perplexity、Goose 手动、Copilot Studio、Open WebUI Static、LibreChat 等
  没有 DCR/CIMD 或要求显式凭据的客户端。现有 `oauth_clients` 表补 `scopes`、`metadata`、`source` 字段。
- **scope**：`wiki:read`、`wiki:write`、`persona:read`。`persona:read` 只对敏感库生效，
  且必须用户显式勾选。
- **按库授权**：授权页列出该用户的库，用户选择「哪个 AI 访问哪些库、只读还是读写」；
  授权结果落 `mcp_grants`，token 绑定 grant。
  - **选择权在用户，不在外部客户端**：客户端只能在 OAuth 请求里要粗粒度 scope
    （`wiki:read` / `wiki:write` / `persona:read`），不能指定 vault id；库范围由用户在
    AA 授权页勾选（全部库 / 指定库 / 单库，可分别给只读或读写）。
  - `wiki_list_vaults` 只返回 grant 内的库；调用 grant 外的 `vault_id` 返回 403
    `vault_not_granted`，并附 step-up 授权提示（重新走授权页扩范围，不能自行扩权）。
  - 用户可在 AA 的 MCP 管理页随时调整库范围或撤销；refresh 仍受 grant 约束。
- **授权 UX（两步，职责分开）**：
  1. **OAuth 授权页 = 首次同意**：显示客户端身份、请求的 scope、以及「将可访问哪些库」
     的清单（默认 = 全部非敏感库，敏感库关闭），可展开逐库调整；点同意才创建 grant。
     不做「静默全库授权」——首次必须让用户看见范围。
  2. **AA 内 MCP 管理页 = 事后管理**：查看当前 grant、收窄/撤销立即生效；新增库或
     只读升读写，若 token 的 OAuth scope 已覆盖则直接在 AA 内生效，否则引导客户端
     重新授权（step-up）。收窄永远不需要客户端参与。
- **token**：access token 短期（15 min），refresh token 轮换；discovery 的 `scopes_supported`
  广告 `offline_access`（ChatGPT 硬要求，LibreChat 也依赖 refresh 续期）；哈希存储、可撤销、
  记录 `last_used_at`；401 响应带 `WWW-Authenticate: Bearer resource_metadata=..., scope=...`。
- **PAT**：给 CLI/stdio 的 scoped token，可撤销，权限不超过 OAuth。
- **安全**：PKCE S256、redirect URI 精确匹配、token 不进日志/query、按 token 限流、
  审计所有授权与撤销事件。

---

## 9. 一致性与写入

- 所有写操作强制 `base_hash`（读接口返回的 sha256）。缺失 → `need_read` 错误；
  不匹配 → `stale` 409 + 当前 hash，AI 重读后合并再写。
- `wiki_create_note` 是 create-only；`wiki_move` / `wiki_trash` 对不存在路径返回明确错误，
  重复删除幂等（已在回收站则返回当前状态）。
- 删除进 `.trash/<batch>/` 并写 manifest；恢复是普通 move 回去。
- server 不缓存正文；iOS、MCP、agent 都经 connector fs RPC 写入，由 hash 守卫解决并发冲突。
- 限流：每 token 搜索 QPS、写入/分钟、附件读取带宽；每用户总配额。

---

## 10. 数据模型（server，Alembic 新增迁移）

- `wiki_vaults`：id、user_id、connector_id、root、name、sensitive、created_at、updated_at、
  last_seen_at；唯一约束 (user_id, connector_id, root)。
- `mcp_resources`：key（如 `wiki-anywhere`）、display_name、endpoint、scopes、risk、
  enabled；种子数据，新增能力只加行。
- `mcp_grants`：id、user_id、client_id、resource_key、scopes、selector（JSON；Wiki 资源下
  是授权的 vault_ids）、created_at、revoked_at。
- `mcp_tokens`：id、grant_id、client_id、user_id、resource_key（audience）、access_hash、
  refresh_hash、expires_at、scopes、revoked_at、last_used_at、created_at。
- `mcp_audit`：id、user_id、client_id、resource_key、vault_id、tool、path、outcome、
  latency_ms、ip、created_at；**不存正文**。
- 现有 `oauth_clients` 扩展字段（scopes、metadata、source）。
- 迁移全部为新增表/列，可回滚；不改现有表语义。

---

## 11. 改动范围

### server（主要改动）

- `agent_server/api/mcp.py`：Streamable HTTP + legacy SSE 两个端点、头路由、`server/discover`、
  `tools/list`、`tools/call`、错误映射、`resultType`；MRTR 可选，不作为客户端兼容前提。
- `agent_server/services/wiki_mcp.py`：工具编排、scope/库校验、限流、审计、错误语义。
- `agent_server/services/wiki_vaults.py`：库注册表。
- `agent_server/api/oauth.py` + `core/oauth_clients.py`：Protected Resource Metadata、
  CIMD/DCR、scope、refresh/revoke、按库授权。
- `core/models.py`、`infra/db/schema.py`、迁移、测试。
- 预计 2000–3000 行（含测试），4–6 个模块。

### connector

- `local/search_index.py`：FTS5 索引、jieba 分词、增量/重建、查询、片段。
- `local/file_ops.py`：`fs.search`；`fs.restore`（复用 move）。
- `server/local_rpc.py` / `local/ops.py`：方法注册。
- `pyproject.toml`：新增 `jieba`。
- 预计 400–700 行（含测试）；无新进程/端口。

### Web

- MCP 授权页：客户端信息、库列表、scope、敏感库确认、同意/拒绝。
- token 管理页：列表、最后使用、撤销。
- 审计页（可 v1.1）：按库/客户端筛选。

### iOS

- 库注册表上报（创建/挂载/删除库时同步 server）与敏感标记。
- 不新增搜索 UI。

### stdio 包

- 本地 stdio ↔ 远端 Streamable HTTP 代理；OAuth 浏览器/设备码登录；配置存系统凭据；
  重连与错误提示。npm 或 uvx 分发，约 150–300 行 + 文档。

### 文档

- `docs/api/wiki-mcp.md`：协议、工具 schema、错误码、鉴权流程。
- 用户文档：如何在 ChatGPT / Claude / Cursor / Codex 里连接。

---

## 12. 可观测与审计

- 每次 `tools/call` 记：user、client、vault、tool、path、outcome、latency、IP；
  不记正文。
- 授权/撤销/token 刷新单独审计。
- 指标：调用量、错误率、搜索 P50/P95、索引构建时长、限流命中。
- 日志与审计保留期可配置；管理端可导出（v1.1）。

---

## 13. 实施顺序与估算

| 阶段 | 内容 | 估算 |
|---|---|---|
| 0 | 真实客户端能力探测（全量矩阵见 `docs/wiki-mcp-client-compat.md`）——**已完成 2026-12-02** | 1–2 天 |
| 1 | 库注册表 + 敏感标记（server/web/iOS） | 3–5 天 |
| 2 | connector 搜索索引 + `fs.search` | 3–5 天 |
| 3 | OAuth 扩展（PRM、scope、grant、refresh/revoke、CIMD/DCR） | 4–6 天 |
| 4 | MCP 核心：无状态端点 + 只读工具 | 3–5 天 |
| 5 | 写工具 + 冲突/幂等 + 审计 | 3–5 天 |
| 6 | 附件 + 恢复 + 限流 | 2–3 天 |
| 7 | stdio 包 + REST/OpenAPI 文档 | 2–3 天 |
| 8 | 真客户端 E2E + 对抗审查 + 文档 | 3–5 天 |

合计约 **3–5 周当量**（估算，含联调与审查；不含 2025-11-25 兼容层，若需要另加 3–5 天）。
每个阶段独立可验收、可回滚；不合并阶段交付。

---

## 14. 风险与回滚

- **协议/客户端兼容**：2026-07-28 较新，真实客户端可能滞后；Phase 0 先探测，
  必要时加兼容层。风险高，优先验证。
- **搜索正确性/性能**：索引可重建；搜索前对账；返回 sha256；大库首次建索引限速。
- **隐私**：正文不出 connector；片段长度受限；审计不存正文；敏感库默认拒绝。
- **OAuth 安全**：PKCE、redirect 精确匹配、resource/audience 绑定、token 哈希、
  CIMD 元数据校验、限流。
- **写入安全**：强制 base_hash，不静默覆盖；trash 可恢复。
- **运维**：`wiki.mcp.enabled` 实例开关默认关；关闭端点即停用；迁移均为新增，回滚不动数据。
- **回滚**：关开关 → 撤销所有 MCP token → 删除索引（可重建）→ 回滚镜像/迁移（如需）。

---

## 15. 验收判据

- **功能**：Claude、ChatGPT、Cursor/Codex 各完成
  list vaults → search → read → write → 冲突 → trash → restore → attachment。
- **权限**：无 token、错 scope、未授权库、敏感库无 `persona:read` → 明确拒绝；
  撤销 token 后立即失效。
- **搜索**：中文 2 字/3 字、英文词、短语、folder 过滤、片段高亮正确；
  1 万篇笔记 P95 < 500 ms（热索引）。
- **一致性**：并发写返回 stale；重复调用幂等；删除可恢复；索引与文件对账无差异。
- **审计**：每次调用有记录（who/client/vault/path/tool/outcome/latency），不含正文。
- **安全**：路径穿越、符号链接、超大/二进制文件、恶意内容、token 泄漏测试通过。
- **兼容**：MCP 与 REST 行为一致；OpenAPI 完整；stdio 包在干净环境可连。
- **回归**：现有 iOS/Web/桌面/会话功能不变；connector + server 测试全绿；
  会话 p95 不恶化 10%，tab 切换红线不变。

---

## 16. 开放问题（实施前确认）

1. 第一批要打通的外部客户端：ChatGPT / Claude / Cursor / Codex / Grok / 豆包，优先级？
   这决定 Phase 0 范围和是否需要 2025-11-25 兼容层。
2. 敏感库策略：「关于我」是否永远不开放，还是允许用户显式开 `persona:read`？
3. 审计保留期与是否需要在 Web 端导出。
4. 搜索片段是否默认返回正文片段；是否需要「仅标题/路径」模式给隐私敏感场景。
5. 是否允许 MCP 写入非当前用户的库（共享库）——默认不允许。
