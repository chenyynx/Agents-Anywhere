# Wiki Anywhere MCP（对外 API）

> 状态：已实现（2026-12-03），协议基线 MCP 2026-07-28。
> 方案与取舍见 [`docs/wiki-mcp-plan.md`](../wiki-mcp-plan.md)，客户端矩阵见
> [`docs/wiki-mcp-client-compat.md`](../wiki-mcp-client-compat.md)。

## 1. 端点与身份

| 项 | 值 |
|---|---|
| MCP server 名称 | **Wiki Anywhere**（`serverInfo.name`） |
| Streamable HTTP | `https://<domain>/api/v2/mcp/wiki` |
| Legacy HTTP+SSE | `GET https://<domain>/api/v2/mcp/wiki/sse`，消息 `POST .../sse/messages/` |
| Resource URI（RFC 8707） | `https://<domain>/api/v2/mcp/wiki` |
| Protected Resource Metadata | `GET /.well-known/oauth-protected-resource/api/v2/mcp/wiki` |
| 授权服务器 | `https://<domain>/.well-known/oauth-authorization-server` |
| 协议版本 | 2026-07-28（主）与 2025-era（SDK 2.x 双时代） |

请求鉴权：`Authorization: Bearer <token>`。无 token 返回 `401`，并带：

```
WWW-Authenticate: Bearer resource_metadata="...", scope="wiki:read wiki:write"
```

## 2. 授权

### 2.1 外部 AI 客户端（OAuth 2.1）

1. 客户端读取 PRM，发现授权服务器。
2. 客户端注册（三选一）：
   - **CIMD**：`client_id` 是公网 HTTPS URL，服务端拉取并缓存元数据；
   - **DCR**：`POST /api/v2/oauth/register`（RFC 7591，兼容旧客户端）；
   - **预注册**：用户先调用 `POST /api/v2/mcp/clients` 创建 `client_id`/`client_secret` 与 redirect URI。
3. 浏览器打开 `GET /api/v2/oauth/authorize?response_type=code&client_id=...&redirect_uri=...&code_challenge=...&code_challenge_method=S256&scope=...&resource=https://<domain>/api/v2/mcp/wiki`。
   - 未登录 → 服务端渲染登录页（邮箱 + 密码）；
   - 已登录 → 服务端渲染授权页：客户端名、请求的权限、可勾选的库；
   - **外部客户端不能自己选择库**；库范围由用户在授权页勾选。
4. 用户同意后回调 `redirect_uri?code=...&state=...`。
5. `POST /api/v2/oauth/token`（`application/x-www-form-urlencoded`）：
   - `grant_type=authorization_code`：`code`、`client_id`、`redirect_uri`、`code_verifier`；机密客户端再加 `client_secret`（或 Basic）；
   - 返回 access token（15 分钟）、refresh token（30 天）、scope。
6. 续期：`grant_type=refresh_token`，refresh token 轮换（旧值立即失效）。
7. 撤销：`POST /api/v2/oauth/revoke`（RFC 7009），`token` + `client_id`（机密客户端带 secret）。

### 2.2 PAT（不支持 OAuth 的客户端）

`POST /api/v2/mcp/pats`（需要 AA 登录 token）：

```json
{
  "name": "Cherry Studio",
  "scopes": ["wiki:read", "wiki:write"],
  "vaultIds": ["vault_..."],
  "expiresInDays": 90
}
```

返回一次性明文 `token`（`apat_...`）。它绑定一个 grant（库范围 + 权限），可在 `GET /api/v2/mcp/tokens` 查看、`POST /api/v2/mcp/tokens/{id}/revoke` 撤销。PAT 没有 refresh，到期需重新创建。

### 2.3 scope

| scope | 含义 |
|---|---|
| `wiki:read` | 列库、搜索、读笔记、列/读附件 |
| `wiki:write` | 写/追加/新建/移动/删除/恢复 |
| `persona:read` | 允许访问标记为「敏感」的库（默认不开放） |

## 3. 工具

所有工具返回 JSON 文本（`content: [{type: "text", text: ...}]`）；`wiki_read_attachment` 对图片返回 `image` content。写工具失败返回 `isError: true`，错误文本以 `stale:`、`vault_not_granted:` 等开头。

| 工具 | scope | 参数 | 返回 |
|---|---|---|---|
| `wiki_list_vaults` | read | — | `{vaults: [{id,name,sensitive,last_seen_at}]}`（敏感库无 `persona:read` 时隐藏） |
| `wiki_search` | read | `vault_id, query, folder?, limit<=50, offset, snippet_chars<=300, mode=all\|any\|phrase` | `{results:[{path,title,snippet,score,modifiedMs,size,sha256}], total, truncated}` |
| `wiki_list_dir` | read | `vault_id, path?, limit<=200, offset` | `{path, entries:[{name,path,type,size}], total, truncated}` |
| `wiki_read_note` | read | `vault_id, path` | `{path, content, sha256, size}`；>1 MB 或二进制拒绝 |
| `wiki_write_note` | write | `vault_id, path, content, base_hash` | `{path, sha256, bytes_written}`；`base_hash` 必填 |
| `wiki_append_note` | write | `vault_id, path, content, base_hash?` | 追加；`base_hash` 不匹配返回 `stale:` |
| `wiki_create_note` | write | `vault_id, path, content?` | create-only，已存在失败 |
| `wiki_move` | write | `vault_id, path, destination` | `{path, previous_path}`；不覆盖 |
| `wiki_trash` | write | `vault_id, path` | `{path, trash_path}` |
| `wiki_restore` | write | `vault_id, trash_path, destination?` | 从 `.trash/` 恢复 |
| `wiki_list_attachments` | read | `vault_id, folder?, limit<=200, offset` | 非 `.md` 附件列表 |
| `wiki_read_attachment` | read | `vault_id, path, max_bytes<=10MB` | 图片 → `image`；文本 → JSON；其它二进制 → 元数据 |

路径规则：所有 `path` 必须相对库根，`..`、绝对路径、`~`、Windows 盘符一律拒绝；服务端解析为绝对路径后再次校验包含关系。

## 4. 错误语义

| 文本 | 含义 |
|---|---|
| `stale: note changed on disk (current sha256=...)` | 写入基线过期；重新 `wiki_read_note` 后合并 |
| `vault_not_granted: ...` | 该客户端没有这个库的授权 |
| `vault_not_found` | 库已删除或未注册 |
| `persona_read_required: ...` | 敏感库需要 `persona:read` |
| `wiki:read scope is required` / `wiki:write scope is required` | scope 不足 |
| `path must stay inside the vault` | 路径越界 |
| `authentication failed` / HTTP 401 | token 缺失、过期或已撤销 |

## 5. 管理 API（AA 登录 token）

| 方法 | 路径 | 说明 |
|---|---|---|
| GET | `/api/v2/wiki/vaults` | 列出当前用户的库 |
| POST | `/api/v2/wiki/vaults` | 注册库（connectorId/root/name/sensitive） |
| PATCH | `/api/v2/wiki/vaults/{id}` | 修改敏感标记 |
| DELETE | `/api/v2/wiki/vaults/{id}` | 删除库登记 |
| GET | `/api/v2/mcp/resources` | 已注册的 MCP 能力 |
| GET | `/api/v2/mcp/grants` | 授权列表（客户端、scope、库） |
| PATCH | `/api/v2/mcp/grants/{id}` | 收窄 scope / 调整库；**加 scope 返回 409，需重新授权** |
| POST | `/api/v2/mcp/grants/{id}/revoke` | 撤销授权（同时撤销其 token） |
| GET | `/api/v2/mcp/tokens` | token 列表（含 last_used） |
| POST | `/api/v2/mcp/tokens/{id}/revoke` | 撤销单个 token |
| GET | `/api/v2/mcp/audit?limit&offset` | 调用审计（不含正文） |
| POST | `/api/v2/mcp/pats` | 创建 PAT |
| POST | `/api/v2/mcp/clients` | 预注册 OAuth 客户端（返回 secret） |

库登记也会在 AA App 打开 Wiki 库时自动完成（wiki WS 连接时 upsert）。

## 6. 客户端配置示例

### Claude / Claude Code / ChatGPT / Cursor / Gemini CLI / Codex

这些客户端支持远端 MCP + OAuth，直接填 URL：

```
https://<domain>/api/v2/mcp/wiki
```

- Claude：Customize → Connectors → Add custom connector；
- ChatGPT：Plugins → Add custom MCP server（Business/Enterprise/Edu 才有写入）；
- Cursor：Customize → MCPs → 添加 URL；
- Claude Code：`claude mcp add wiki --transport http https://<domain>/api/v2/mcp/wiki`；
- Codex：`codex mcp add wiki --url https://<domain>/api/v2/mcp/wiki`，然后 `codex mcp login wiki`；
- Gemini CLI：`gemini mcp add --transport http wiki https://<domain>/api/v2/mcp/wiki -s user`，再 `/mcp auth`。

### 不支持 OAuth 的客户端（AnythingLLM / Cherry Studio / Chatbox / LobeChat / JetBrains）

先创建 PAT，再把 URL 与 `Authorization: Bearer apat_...` 填进客户端的 headers：

```json
{
  "mcpServers": {
    "wiki": {
      "type": "streamableHttp",
      "url": "https://<domain>/api/v2/mcp/wiki",
      "headers": { "Authorization": "Bearer apat_..." }
    }
  }
}
```

JetBrains AI Assistant 没有内置 OAuth：用 `mcp-remote` 代理或上面的静态 header。

### stdio 客户端

```bash
npx wiki-anywhere-mcp --url https://<domain>/api/v2/mcp/wiki --token apat_...
```

包源码：`packages/wiki-anywhere-mcp/`；只把 stdio JSON-RPC 转发到远端，保留 `Mcp-Session-Id`，兼容 2025-era `initialize`。

## 7. 隐私与审计

- 正文与搜索索引都在 connector 主机；server 只收到查询、结果和片段。
- 审计记录：user、client、vault、tool、path、outcome、latency、IP；**不记录正文**。
- 敏感库默认不进入授权页；只有客户端请求 `persona:read` 且用户勾选后才可见。
- token 仅存 SHA-256 哈希；access token 15 分钟，refresh 30 天并轮换。
- 端点按 token/用户限流；登录页 5 分钟 10 次失败上限（单 worker 内存计数）。
