# Wiki MCP 客户端兼容性探测（Phase 0）

> 日期：2026-12-02 · 对应 `docs/wiki-mcp-plan.md` §3 / §13 Phase 0
> 目的：确认外部客户端支持的 MCP 协议版本、传输与鉴权，决定是否需要自研 2025-11-25 兼容层。
> **结论先行：2026-07-28 为主；官方 Python SDK 2.x 同时服务 2026-07-28 与 2025-era，兼容层交给 SDK，不自研两套协议。ChatGPT 额外硬要求 refresh token + discovery 广告 `offline_access`。**

---

## 1. 客户端矩阵

| 客户端 | 传输 | 鉴权 | 协议版本证据 | 限制 / 备注 |
|---|---|---|---|---|
| **Claude Code**（本地） | Streamable HTTP + stdio | OAuth / Bearer | 本机 bundle 字符串含 `2026-07-28`（27 处）、`2025-11-25`（11 处）、`2025-06-18`（5 处）→ 支持新版并保留旧版协商 | 本机实测对象；版本字符串只证明能力存在，仍要真连验证 |
| **Claude 产品 / API connector** | 远端 Streamable HTTP + SSE | OAuth Bearer | Anthropic 公告「support for MCP 2026-07-28 is rolling out across Claude products」（claude.com blog，经第三方转引） | API connector 只支持 tool calls；server 必须公网 HTTP；本地 stdio 不能直连 |
| **ChatGPT** | 远端 HTTPS MCP（仅 Web） | OAuth；**必须能发 refresh token** | 官方帮助文档未写协议版本 | 要求 discovery（`.well-known/openid-configuration` 或 `oauth-authorization-server`）在 `scopes_supported` 广告 `offline_access` 或等价能力，否则授权到期后失联；Full MCP 仅 Business/Enterprise/Edu，Pro 只能 read/fetch；不能连本地 server，私有网络用 Secure MCP Tunnel |
| **Cursor / Grok Build** | Streamable HTTP + SSE | OAuth：静态 Client ID/Secret 或 DCR | 官方文档未写协议版本 | 固定 redirect：`https://www.cursor.com/agents/mcp/oauth/callback`、`http://localhost:8787/callback`；静态 OAuth 场景要求提供预注册 client |
| **Codex CLI** | Streamable HTTP + stdio | Bearer token（env var）或 `codex mcp login` OAuth | 官方文档未写协议版本；2026-07 仍有 MCP 相关变更（CLI 0.146.0） | `codex mcp add --url ... --bearer-token-env-var ...`；PAT 路径可用 |
| **Grok / 豆包** | 待核实 | 待核实 | 未找到可引用的官方文档 | 列为开放项，不写假设 |

---

## 2. 结论与对方案的影响

1. **协议版本**：以 **2026-07-28** 为主实现。官方 Python SDK 2.x 已同时支持 2026-07-28 与 2025-era
   （microsoft/agent-framework #8245：*"support both protocol eras through the mcp 2.x SDK, which
   speaks 2026-07-28 and still serves every 2025-era peer"*；Cloudflare MCP v2 博文亦确认新版 Python SDK）。
   因此方案 §13 的「2025-11-25 兼容层 3–5 天」预算可下调，但必须做真客户端验证，不能只看 SDK 声明。
2. **鉴权**：ChatGPT 要求 refresh token 与 `offline_access`（或等价 scope）出现在 discovery 的
   `scopes_supported`。现有 OAuth server 需要补 refresh token 轮换与该元数据字段；这是硬门槛。
3. **传输**：所有目标客户端都支持 Streamable HTTP；SSE 只作为 Claude 的旧路径兼容，不作为主传输。
   stdio 包用于本地客户端（Codex、Claude Code 等）。
4. **公网入口**：ChatGPT 只连公网 HTTPS，AA server 本身满足；本地 connector 不直接暴露。
5. **OAuth 客户端形态**：Cursor 支持静态 Client ID/Secret，ChatGPT/Claude 走动态发现；服务端要同时支持
   预注册 client（现有 `oauth_clients`）、DCR 与 CIMD。
6. **PAT**：Codex 的 `bearer_token_env_var` 场景需要可撤销的 scoped PAT，保留为次要路径。

---

## 3. 待验证（真机 / 真客户端）

- [ ] 用官方 Python SDK 2.x 起一个 echo MCP server，分别连 Claude Code、Claude 产品、ChatGPT、Codex，记录实际协商到的协议版本与失败点。
- [ ] 确认 ChatGPT 当前是否已支持 2026-07-28（官方文档未写，需实测）。
- [ ] Cursor 用静态 OAuth 与 DCR 各连一次。
- [ ] Grok / 豆包官方文档补齐。
- [ ] 确认 SDK 2.x Python 包的确切版本与 dual-era API；实施时在 `server/pyproject.toml` 写版本下界（仓库不提交 lockfile）。

---

## 4. 来源

- MCP 2026-07-28 规范 changelog：https://modelcontextprotocol.io/specification/2026-07-28/changelog
- MCP 2026-07-28 发布博文：https://blog.modelcontextprotocol.io/posts/2026-07-28/
- MCP 授权规范（2026-07-28）：https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization
- Anthropic MCP connector（Messages API）：https://platform.claude.com/docs/en/agents-and-tools/mcp-connector
- ChatGPT 自定义 MCP server 帮助文档（2026-12-02 抓取）：https://help.openai.com/en/articles/12584461-connecting-custom-mcp-servers-in-chatgpt
- Cursor / Grok Build MCP 文档：https://docs.grok.com/build/agents-window/mcp（cursor.com/docs/mcp 当前跳转至此）
- Codex CLI MCP 配置（第三方整理，官方镜像）：https://www.verdent.ai/guides/codex-cli-mcp-setup-guide
- mcp 2.x SDK 双时代支持（microsoft/agent-framework #8245）：https://github.com/microsoft/agent-framework/issues/8245
- Cloudflare「The next generation of MCP」：https://blog.cloudflare.com/mcp-v2
