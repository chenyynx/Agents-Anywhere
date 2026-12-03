# Wiki MCP 客户端兼容性（Phase 0）

> 日期：2026-12-02 · 对应 `docs/wiki-mcp-plan.md` §3 / §13 Phase 0
> 目标：**支持市面上的热门 MCP 客户端**，不是只挑几个。本文给出客户端矩阵、由此推导出的服务端兼容面、以及分层验收清单。
> 结论先行：热门客户端在**传输**和**鉴权**上分成几类；服务端只要覆盖 **3 种传输 × 4 种鉴权模式 × 双协议时代**，并保持 tools-only，就能覆盖绝大多数客户端；剩下的是逐个真机/真客户端验收和配置文档。

---

## 1. 客户端矩阵（按类型）

来源：各厂商官方文档 + Tempreon 2026-11-15 复核表 + 本机实测；未注明"已验证"的均为文档声明，尚未真连。

### 1.1 聊天应用

| 客户端 | 远端传输 | 鉴权 | 限制 / 备注 |
|---|---|---|---|
| **Claude**（web/desktop/mobile） | HTTPS 远端 | OAuth（Claude 身份自动注册或自带 client）；部分账号支持 request headers | Free 限 1 个 custom connector；Team/Enterprise 由 Owner 先加组织 connector；从 Anthropic 云端发起，web/desktop 添加后移动端可见 |
| **ChatGPT** | 公网 HTTPS（仅 Web） | OAuth（**必须能发 refresh token**，discovery 广告 `offline_access`）或无鉴权 | Full MCP（含写）限 Business/Enterprise/Edu；Pro 只有 read/fetch；不能连本地 server；私有网络用 Secure MCP Tunnel |
| **Gemini**（consumer app） | URL 自定义 app | 浏览器同意页；支持自动注册，否则在 Advanced 里填凭据 | 18+、美国、个人 Google 账号、History 开、英文；web 添加后移动端可用 |
| **Grok** | URL 自定义 connector | OAuth 或 API key，应用内完成 | 必须公网可达，拒绝 localhost/私网；Business/Enterprise 由管理员先配 |
| **Perplexity** | Streamable HTTP 或 SSE | None / API Key / OAuth 2.0；无 discovery/DCR 时会要 client ID+secret | Pro/Max/Enterprise；Enterprise 默认关闭，需管理员开 |
| **Mistral Vibe**（原 Le Chat） | URL（自动识别） | None / OAuth 2.1 DCR / Bearer / Basic 自动检测 | 全计划可用（beta）；工具列表不自动刷新，需手动 Refresh |
| **Meta Muse** | Custom Connector（可在聊天里让 Muse 从 MCP URL 创建） | OAuth | 消费版与 Muse Code 能力不同：Muse Code CLI 明确支持 `mcp_servers`（stdio / streamable_http）+ `muse mcp login`；消费版自定义 connector 的资料说法不完全一致，需实测 |
| **Hark Pro** | **不支持 MCP** | — | Brett Adcock / Hark 的主动式 AI（云端浏览器 computer-use），2026-10 发布时官方文档没有 MCP/插件/API；只能浏览器自动化，不是 MCP 客户端 |
| **LibreChat** | `streamable-http` / `sse` | API Key（每用户）或 OAuth（显式 authorization/token URL、client id/secret、redirect） | 自托管；OAuth 支持 refresh token 自动续期 |
| **Cherry Studio** | Streamable HTTP（`type: streamableHttp`） | Headers（Bearer）；OAuth 未证实 | 桌面；可用 JSON 导入/`cherrystudio://` 深链 |
| **Chatbox** | URL 远端或 stdio | 配置 headers（OAuth 未证实） | 桌面/移动；`chatbox://mcp/install` 深链 |
| **LobeChat / LobeHub** | Streamable HTTP | API Key（headers）；OAuth 未证实 | Skills → Add Custom MCP Skill |
| **Open WebUI** | Streamable HTTP only | 每用户 OAuth 2.1（DCR 或静态 client）或 Bearer/none | 管理员注册 server；v0.6.31+；Docker 访问宿主用 `host.docker.internal` |
| **LM Studio** | 远端 HTTP | OAuth（v0.4.10+） | 本地桌面；小模型工具调用不稳 |
| **Raycast** | HTTP | OAuth Dynamic | 付费计划（Pro/Pro+/Max） |
| **AnythingLLM** | Streamable / SSE | Headers / API key；**OAuth 尚未支持**（issue #6396） | 无 OAuth → 走 PAT 或 mcp-remote 代理 |
| **扣子 Coze** | 内置 MCP 客户端，可加自定义 MCP 服务 | 待核实 | 豆包 App 本身是否支持自定义 MCP 未证实 |

### 1.2 IDE / 编辑器

| 客户端 | 远端传输 | 鉴权 | 限制 / 备注 |
|---|---|---|---|
| **Cursor** | 原生 Streamable HTTP | OAuth，首次连接自动 DCR；也支持静态 OAuth client | 无计划门槛；`~/.cursor/mcp.json` |
| **VS Code + GitHub Copilot** | 原生 HTTP（Streamable HTTP，SSE 回退） | 浏览器 OAuth（1.143+ 默认 harness） | 需 Copilot 订阅；Business/Enterprise 组织策略默认关闭，需管理员开 |
| **JetBrains AI Assistant** | 远端 HTTP（2025.3+） | **无内置 OAuth**：用 `mcp-remote` 代理，或静态 bearer header | 需 AI Assistant 插件 + 付费 AI tier；Junie 有自己的 Authorize |
| **Zed** | 原生远端 | OAuth（Authenticate 按钮）或 `Authorization` header（二选一） | 无计划门槛；ACP 外部 agent 下 OAuth server 的工具可能不显示（已知 issue） |
| **Windsurf（Devin Desktop）** | Streamable HTTP + SSE 回退 | OAuth（`devin mcp login`） | Enterprise 有 MCP 开关/allowlist |
| **Cline** | Streamable HTTP（必须显式 `type: streamableHttp`，否则当旧 SSE） | OAuth（v4.1.7+ 支持预注册 client）或 headers 静态 token | 开源、BYOK |
| **Roo Code / Kilo Code** | 继承 Cline | 同 Cline | 未单独验证 |
| **Continue** | 文档只列 stdio | — | 远端未证实 → 用 stdio 包覆盖 |

### 1.3 CLI / Agent

| 客户端 | 远端传输 | 鉴权 | 限制 / 备注 |
|---|---|---|---|
| **Claude Code** | Streamable HTTP | 浏览器 OAuth（`claude mcp login`） | 配置项必须有 `type`；同 claude.ai 账号会加载 connectors |
| **OpenAI Codex** | Streamable HTTP | `codex mcp login` OAuth，或 bearer token env var / http headers | CLI、IDE 扩展、ChatGPT desktop 共用 config |
| **Gemini CLI** | Streamable HTTP | `/mcp auth` OAuth | 2026-06 后免费个人计划调整，需 API key 或企业 license |
| **Qwen Code** | Streamable HTTP（`httpUrl`） | 自动 DCR，`/mcp` → Authenticate | `url` 在旧文档里仍表示 SSE |
| **OpenCode** | remote HTTP | 自动 discovery | v1/v2 配置结构不同，`type` 必填 |
| **Kiro** | URL-only entry | 自动尝试 DCR，失败回退默认 client | IDE/CLI 无计划门槛；IAM/API key 登录时管理员可禁用/allowlist |
| **GitHub Copilot CLI** | Streamable HTTP / SSE | 浏览器 OAuth；v1.0.83+ 支持 CIMD；也支持 headers | 所有 Copilot 计划；企业 allowlist |
| **Warp** | Streamable HTTP / SSE | OAuth（本地 agent），云端 run 需 managed MCP | 全计划；云端无法完成交互 OAuth |
| **Goose** | `streamable_http` | DCR 或 CIMD；否则手动 client id/secret | 组织可设 `GOOSE_ALLOWLIST` |
| **n8n** | SSE / Streamable HTTP | OAuth2、Bearer、headers、None | MCP Client Tool 节点 |
| **Microsoft Copilot Studio** | Streamable HTTP | DCR 自动、Dynamic、Manual（client id/secret） | Maker/管理员流程；需 Copilot Credit |
| **通义灵码** | stdio + SSE | 待核实 | 只确认了 stdio/SSE，Streamable HTTP 未证实 |
| **MCP Inspector / Postman / MCPJam** | 全传输 | 测试用 | 我们自己的 E2E 工具 |

---

## 2. 由此推导的服务端兼容面

要"所有客户端都能做"，服务端必须覆盖以下组合，而不是只实现一种：

### 2.1 传输（三种都要）

1. **Streamable HTTP**（主）：`/api/v2/mcp/wiki`；2026-07-28 + 2025-era 由官方 SDK 2.x 处理。
2. **Legacy HTTP+SSE**：给 Perplexity、AnythingLLM、通义灵码等只认 SSE 的客户端（独立端点或同端点协商）。
3. **stdio 包**：给 Continue、Claude Desktop 本地配置、以及不想走 OAuth 的本地客户端。

### 2.2 鉴权（四种模式）

1. **OAuth 2.1 + DCR**（Cursor、VS Code、Claude、Codex、Gemini CLI、OpenCode、Kiro、Goose 等）。
2. **OAuth 2.1 + CIMD**（GitHub Copilot CLI、Goose、Kiro 等；作为 DCR 的首选替代）。
3. **OAuth 2.1 + 预注册 client（client_id/secret）**（Cursor 静态、Perplexity、Goose 手动、Copilot Studio Manual、Open WebUI Static、LibreChat 配置式）。
4. **Bearer PAT / 自定义 header**（Cherry Studio、Chatbox、LobeChat、AnythingLLM、JetBrains header、Cline headers、Codex bearer env var）。

外加：

- **refresh token + `offline_access`**：ChatGPT 硬要求；LibreChat 也依赖 refresh 自动续期。
- **固定 redirect URI**：Cursor `https://www.cursor.com/agents/mcp/oauth/callback`、LibreChat 部署自己的 `/api/mcp/<name>/oauth/callback` 等；DCR 时按请求注册，预注册时允许配置。
- **401 挑战**：`WWW-Authenticate: Bearer resource_metadata=..., scope=...`；`403 insufficient_scope` 触发 step-up。

### 2.3 协议与能力面

- **协议**：2026-07-28 主 + 2025-era（含 2025-06-18/2025-11-25）；SDK 2.x 双时代。
- **只依赖 tools**：不要求客户端支持 resources/prompts/elicitation/MCP Apps/Tasks；写确认由客户端自身的工具审批完成，服务端不强制 MRTR。
- **结果格式**：纯文本 + 结构化 JSON 双份；不返回客户端可能不认的富内容。
- **工具数量**：控制在 12–15 个，描述简短，避免客户端工具列表截断/上下文膨胀。
- **调用时长**：单次 < 10s；搜索分页；大附件走一次性下载 URL，不在工具结果里塞大 base64。

### 2.4 HTTP / 部署细节（容易被忽略但会直接导致连不上）

- **公网 HTTPS**；Grok 明确拒绝 localhost/私网。
- **不要 307/308 重定向**：`/mcp` 与 `/mcp/` 都直接 200；OpenAI/Claude 客户端在重定向上出过问题。
- **CORS**：浏览器型客户端（Open WebUI 前端、LibreChat Web）需要按 origin 放行；服务端到服务端调用不受影响。
- **反代放行**：`Mcp-Method`、`Mcp-Name`、`MCP-Protocol-Version`、`Authorization`、`Accept: application/json, text/event-stream`；Cloudflare/nginx 不得改写或剥离。
- **GET 行为**：旧客户端会探测 GET SSE；新规范用 `subscriptions/listen`。两种都按规范响应，不要用 404 糊弄。
- **错误**：标准 JSON-RPC error + 合适的 HTTP 状态；401 带挑战、403 带 scope、404 未知工具。

---

## 3. 验收分层（不可能一次全真机，但要分级）

### Tier 1 — 发布门槛（必须真客户端 E2E）

Claude（web/desktop）、Claude Code、Grok、Meta Muse（消费版 + Muse Code CLI 二选一）、Gemini CLI、ChatGPT、Cursor、VS Code Copilot、Codex。

每个客户端跑完整链路：发现 → 授权 → list vaults → search → read → write → 冲突 → trash → restore；记录实际协商的协议版本、鉴权模式、失败点。

### Tier 2 — 上线前冒烟（配置文档 + 至少一次连接/工具调用）

Perplexity、Mistral Vibe、Windsurf、Cline、Zed、JetBrains（mcp-remote）、Goose、Kiro、OpenCode、GitHub Copilot CLI、Warp、LM Studio、Raycast、Open WebUI、LibreChat、Cherry Studio、Chatbox、LobeChat、AnythingLLM（PAT）、扣子 Coze、Microsoft Copilot Studio、n8n。

### Tier 3 — 尽力兼容 / 文档待核实

Continue（stdio）、通义灵码（SSE）、豆包 App（是否支持自定义 MCP 未证实）、NextChat（未证实）、Roo/Kilo（随 Cline）、其它长尾客户端。

---

## 4. 结论与对方案的影响

1. **服务端做三传输 + 四鉴权 + tools-only**，这是覆盖"所有热门客户端"的最小完备面；只做 Streamable HTTP + OAuth 会漏掉 AnythingLLM、Cherry Studio、Chatbox、LobeChat、JetBrains 等。
2. **PAT 不是可选**：它是无 OAuth 客户端（AnythingLLM 等）和 CLI/代理场景的兜底，必须可撤销、可限权。
3. **预注册 OAuth client 是必做**：Perplexity、Goose 手动、Copilot Studio、Open WebUI Static、Cursor 静态、LibreChat 都需要 client_id/secret 或显式 OAuth 配置。
4. **ChatGPT 的 refresh/offline_access 是硬门槛**，OAuth server 必须先补。
5. **MCP 2026-07-28 为主、SDK 2.x 双时代**；不自己写两套协议。
6. **协议版本、鉴权细节、计划门槛会变**；这份矩阵按季度复核，客户端实测结果写回本文件。

---

## 5. 待验证 / 待补文档

- [ ] 豆包 App 是否支持自定义 MCP（目前只确认扣子 Coze 有内置 MCP 客户端）。
- [ ] NextChat、通义灵码的 Streamable HTTP/OAuth 支持。
- [ ] Cherry Studio、Chatbox、LobeChat 是否有 OAuth（当前只确认 headers/API key）。
- [ ] ChatGPT 实际协商到的协议版本。
- [ ] Continue 远端 MCP 支持。
- [ ] 每个 Tier 1 客户端的真实授权流程截图/配置片段，落进 `docs/mcp-clients/<client>.md`。

---

## 6. 来源

- MCP 2026-07-28 规范：https://modelcontextprotocol.io/specification/2026-07-28/changelog
- MCP 授权规范：https://modelcontextprotocol.io/specification/2026-07-28/basic/authorization
- Tempreon「Which AI Apps Support Custom MCP Servers」2026-11-15 复核：https://tempreon.com/guides/which-ai-apps-support-custom-mcp-servers
- Nimbalyst「Best MCP Clients in 2026」：https://nimbalyst.com/blog/best-mcp-clients-2026/
- Anthropic MCP connector：https://platform.claude.com/docs/en/agents-and-tools/mcp-connector
- ChatGPT 自定义 MCP：https://help.openai.com/en/articles/12584461-connecting-custom-mcp-servers-in-chatgpt
- Cursor / Grok Build MCP：https://docs.grok.com/build/agents-window/mcp
- VS Code MCP：https://code.visualstudio.com/docs/agent-customization/mcp-servers
- JetBrains MCP：https://www.jetbrains.com/help/ai-assistant/mcp.html
- Zed MCP：https://zed.dev/docs/ai/mcp
- Cline MCP：https://docs.cline.bot/mcp/mcp-overview
- Codex MCP：https://learn.chatgpt.com/docs/extend/mcp
- Gemini CLI MCP：https://geminicli.com/docs/tools/mcp-server/
- OpenCode MCP：https://opencode.ai/docs/mcp-servers/
- Kiro MCP：https://kiro.dev/docs/mcp/configuration/
- Goose：https://goose-docs.ai/docs/getting-started/using-extensions/
- LM Studio：https://lmstudio.ai/docs/app/mcp
- LibreChat MCP：https://www.librechat.ai/docs/features/mcp
- Chatbox MCP：https://docs.chatboxai.app/en/guides/mcp
- LobeChat MCP：https://lobehub.com/blog/mcp-in-lobehub-what-is-it-and-how-to-set-it-up
- Cherry Studio MCP：https://developer.mescius.com/mcp/docs/configure-your-ai-client/desktop-and-chat-clients/cherry-studio
- AnythingLLM MCP：https://docs.anythingllm.com/mcp-compatibility/overview
- Open WebUI MCP：https://docs.openwebui.com/features/extensibility/mcp/
- 扣子 MCP：https://docs.coze.cn/mcp
- mcp 2.x SDK 双时代：https://github.com/microsoft/agent-framework/issues/8245
- Cloudflare MCP v2：https://blog.cloudflare.com/mcp-v2
