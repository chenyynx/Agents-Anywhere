# Agents Anywhere — Agent 工作指南

本文件写给在本仓库中工作的编码 Agent（Codex、Claude Code 等）。面向人的说明见 [docs/README.md](docs/README.md)；本文件只保留 Agent 做出正确修改所需的内容。

## 项目是什么

Agents Anywhere 是一个跨设备的 Agent 工作台。工作设备上的 **Connector** 连接并运行 Codex、Claude Code、DSH 等 Runtime；**Server** 负责账号、会话、Timeline 和转发；**Desktop / Web / Android / iOS** 客户端通过 Server 查看会话、回复审批、管理文件与终端。当前产品版本为 2.x，API namespace 为 `/api/v2`。

## 目录地图

| 目录 | 内容 | 技术栈 |
| --- | --- | --- |
| `server/` | API、实时通道、存储；分层规则见 [Server 架构](docs/server-architecture.md) | Python 3.12、FastAPI、PostgreSQL、Redis、Alembic、uv |
| `connector/` | 工作设备侧进程，连接 Server 并驱动 Runtime | Python、uv |
| `web-next/` | Web 客户端（另有自己的 [AGENTS.md](web-next/AGENTS.md)） | Next.js、TypeScript、Yarn |
| `desktop-workbench/` | **当前**桌面客户端，内含受管理的本机 Connector | Electron、TypeScript、Yarn |
| `android/` | Android 客户端，见 `android/ARCHITECTURE.md` | Kotlin、Gradle、JDK 17 |
| `ios/` | iOS / iPadOS 客户端，见 `ios/ARCHITECTURE.md` | Swift、Xcode |
| `dsh-bridge-next/` | **当前** DSH 插件（npm 包，也随 DSH Desktop 分发） | TypeScript、Yarn |
| `contracts/` | 跨端契约与 fixtures，按 `<name>/<version>/` 组织 | JSON Schema / 文档 |
| `docker/` | 自托管部署与本地数据库 compose | Docker Compose |
| `docs/` | 使用、开发、API、Runtime 协议、发布说明 | — |

不在当前主线上开发的目录：

- `desktop-next/`、`dsh-bridge/`：已分别被 `desktop-workbench/`、`dsh-bridge-next/` 取代，除非任务明确要求，否则不要修改。
- `_deprecated/`、`_reference/`，以及各子项目内同名目录：历史代码或参考实现，不参与构建，不要从中导入。
- `docs/` 中名字带 proposal、plan、target、gap 的文档，以及 `docs/migrations/`：描述设计或某个时间点的状态，使用前要和源码、契约核对。

## 开发与验证

完整说明见[开发指南](docs/development.md)，要点如下：

- 仓库根目录**没有**统一的构建命令，每个子项目单独安装依赖、单独检查。
- **不提交 lockfile**（`yarn.lock`、`uv.lock`、`package-lock.json` 等已被 `.gitignore` 忽略），不要把它们加回来。
- 只运行和修改有关的 headless 检查：
  - Server：`cd server && uv run ruff check . --exclude .venv && uv run pytest -q`
  - Connector：`cd connector && uv run ruff check connector tests && uv run pytest -q`
  - Web：`cd web-next && yarn test && yarn typecheck && yarn protocol:check`
  - Desktop：`cd desktop-workbench && yarn test:main && yarn renderer:typecheck`
- 本地联调用 `./local-up.sh`（Server + Web，可加 `--with-connector`）或 `./desktop-local-up.sh`。**不要**使用 `--reset-data`，除非用户明确要求，因为它会删除本地数据库。
- Server 测试不能连接生产数据库，也不要把生产 URL 带进测试进程。
- Headless 检查通过，不等于真实安装、OAuth 回调或远程 Runtime 会话已经验证。汇报时要说明哪些验证没有做。
- CI 覆盖：`.github/workflows/backend-ci.yml` 跑 Server 与 Connector 的 ruff + pytest（push 到 `dev` 或 PR 涉及 `server/`、`connector/` 时触发）；`.github/workflows/ios-build.yml` 跑 iOS 单测与 unsigned IPA。Web、Desktop、Android、dsh-bridge-next 仍要靠本地检查。
- **测试跑在哪儿**：本地只跑与改动相关的测试文件（如 `uv run pytest tests/test_timeline.py -q`）。Server 全量套件（约 1200 个用例）在普通开发机上很慢且吃内存，放到资源更充足的内部测试机上跑全套；不要在本机串行跑全量。
- **CI 是权威门禁**：push 到 `dev`（或开 PR）后以 `backend-ci.yml` 的结果为准。注意本仓库**不提交 lockfile**，依赖按版本下界解析，本地环境与 CI 拉到的版本可能不同——**本地绿不等于 CI 绿**，反之亦然。
- **复杂 iOS bug 修完后要收尾**：Bug 经验库条目必须带证据（诊断 `kind` + 时间戳 + 具体数值、commit SHA、出包包号），真机确认后才标「已确认」；根因藏在日志看不见的状态里时，顺手补一条低频、只在变化时写的诊断行（例：`timeline.compact.row`）。
- **iOS tab 切换性能红线（2026-11-27 定）**：切 tab 目前不卡（b1699 基线：`shell.tabs.frame` worstMs 中位 ≈89ms、p90 ≈108ms、常态无 >200ms；那次 182ms 是 `app.launch` 叠加）。任何改 shell 容器 / 页面生命周期 / 时间线 apply 的提交，出包前必须在真机对照这三个数：**中位不得 >120ms，不得出现可复现的 >200ms 常态窗口**；达不到就回退，不合并。改动必须能一键回退（开关或独立 commit）。

## 跨端修改的规则

- **契约优先**：修改 API 字段、实时事件或 Runtime 协议时，先更新 `contracts/` 或 `docs/api/`，再同步修改 Server、Connector 和所有受影响的客户端。Web / Desktop 的 `protocol:check` 用来发现契约偏差。
- **能力驱动**：各 Runtime 支持的功能不同，客户端应当根据有效能力（见 [capabilities](docs/api/capabilities.md)）显示或隐藏功能，不要按 provider 名称写死判断。
- **Server 分层**：`core` 不能导入外层；`services` 不能导入 FastAPI、API 模块或具体的 `Store`。这些规则由 `server/tests/test_architecture_boundaries.py` 强制检查。
- **数据库**：schema 变化需要新增 Alembic 迁移 `server/migrations/versions/v2_N.py`，编号接着现有最大值递增，不要修改已发布的迁移。
- 多端功能（例如排队消息、计划审阅）通常要同时修改 Web、Desktop、Android、iOS。如果只修改了其中一部分，要在 PR 中写明哪些端还没有跟进。

## 版本号

遵循[版本号规则](docs/versioning.md)：`2.0.x` 是各端独立的小版本更新，`2.x.0` 是接口更新，`x.0.0` 是架构变更。只有 PATCH 允许各端不同；修改跨端接口时不能只升 PATCH，并且升 MINOR 或 MAJOR 时要更新**所有端**的版本号（文件位置见该文档）。

## 提交与 PR

- **从最新的 `core` 创建分支**。本仓库是上游 `anywhere-labs/Agents-Anywhere` 的下游镜像；当前默认开发线是 `core`（2026-11-28 pp 定），`beta` / `next` 仍在但只有明确要求才动；`dev` 已冻结、不再合入；`main` 只用来同步上游，不要从它建分支。部署以部署工作副本为准。
- 分支名用朴素名（`fix/<topic>`、`feat/<topic>`、`docs/<topic>`），**不带工具或署名前缀**（`codex/`、`cc/` 都不用）。
- 提交信息使用 Conventional Commits，并带上作用域，例如 `fix(dsh): ...`、`feat(android): ...`、`docs(ios): ...`。正文可以用中文或英文。
- 一个 PR 只做一件事。不要顺手提交与任务无关的本地改动、部署检查点或调试产物（`.local-dev/`、截图、日志）。
- 不要提交凭据、签名证书、`.env` 文件或生产地址中的密钥。签名、公证和发布流程见各子项目的 README。

## 文档

- 面向用户的文档以中文为主；README 有中英两个版本（`README.md` / `README.en.md` / `README.zh-CN.md`），修改其中一个时要同步其他版本。
- 功能或接口变化后，更新对应的 README、`docs/` 页面或发布说明，不要让文档描述已经不存在的行为。

## iOS Bug 经验库（本仓库内条目）

条目规则见上文「复杂 iOS bug 修完后要收尾」。未经真机确认的条目标「未确认」，确认后补包号并改为「已确认」。

- **缓存会话打开后约 0.25s 整页下移 1pt（3px）**（未确认，待真机验证；2026-12-03）
  - 证据：b1923 日志 2026-12-02 22:45:07.352 `timeline.firstPaint.transition items=12 parked=97`，同帧 `timeline.mover action=inset insetBefore=0 insetAfter=68 offsetBefore=-113 offsetAfter=-113`；`timeline.row.height` 只记 ≥3pt，1pt 改正没有痕迹。
  - 根因（代码推断）：首屏在抽屉收起期间（navigationSuspended）挂载，`hostedContentHeightReported` 在 suspended 时直接丢弃几何上报；`onGeometryChange` 只在首次布局和变化时触发，首测量丢失，抽屉停稳后由 settle 兜底拟合/重配改正 1pt，贴底页被 UIKit 夹紧 offset，整页一帧下移。
  - 修复：c0e3d6c96、ce77ba7bc、95436e7b3。suspended 上报改为暂存，首屏期间下一轮 runloop 在 `landContentInstantly` 内落地；新诊断 `timeline.settle.offset`（phase=row/land）。开关 `TimelineSuspendedHeightLanding.enabled`。
  - 验证要点：打开缓存会话看 `timeline.settle.offset phase=land` 是否出现在 reveal 前后 1–2 帧内，且之后没有 visible 行的 ±1 改正。
- **打开已有会话导航头先闪新会话态（文件夹图标 + 灰色扫光标题）0.3–0.8s**（未确认，待真机验证；2026-12-03）
  - 证据：22:45:07.331 `session.open cached=1` → 22:45:08.436 `timeline.state fresh=1`（约 1.1s）；同一会话两次打开 `session.page.appear` 的 model 不同（sess_SI8tmT35… 45:15.805 / 45:24.453），即每次新建 SessionChatModel，contextUsage 从空开始。
  - 修复：cd72049ff。按会话记住上次显示的上下文读数（`ChatHeaderContextMemo`）；已知缓存会话重开 1.5s 宽限内不显示 `.syncing` 扫光。开关 `ChatHeaderImmediateSessionState.enabled`。
- **顶部导航栏 scroll-edge 模糊晚 1–2 帧出现**（未确认，待真机验证；2026-12-03）
  - 证据：无日志项（纯视觉，用户录屏描述）。
  - 根因（代码推断）：时间线 collection view 比页面 chrome 晚一帧挂载，旧页面延后释放，导航栏靠后续布局才推断到新的 top-edge 滚动视图。
  - 修复：a5a5298a0。collection view 在首次出现/布局时主动 `setContentScrollView(_:for: .top)`，新页面接管、旧页面让出。开关 `TimelineTopEdgeBlurEarly.enabled`。
- **回顶/翻到分页边界时不转圈、不自动加载，要手拉**（未确认，待真机验证；2026-12-03）
  - 证据：b1926 日志 2026-12-03 03:45，uuIzeg/wk69mw 多次 `settle end off=-113`（用户点状态栏回顶）后没有新的 `begin`；加载行非加载时高度 0（`row.overlap lower=prompt:older lowerH=0`），所以没转圈＝没发请求。
  - 根因（代码推断）：`maybeAutoLoadOlder` 在 `isHistoryPrependActive`（上一页 paging/settling/插入未结清）时直接 return；settle 结束后视口不动就没有新的 publish，这一枪丢了。
  - 修复：b1927。改为延后重试（250ms，直到前一页结清或视口离开顶部带）；新诊断 `timeline.history.autoOlder action=fire/defer/skip`。
- **分页后锚点丢失（`reanchor order(lost-row)`），偏移差一个步骤组高度**（未确认；2026-12-03）
  - 根因：步骤组 id 是 `steps:<首步>`，向上翻页把更早的步骤并进同一组会改名，锚点项消失；按 orderSeq 兜底选到下一项但沿用旧 into。
  - 修复：b1927。锚定时记下下一个可锚项及其相对距离，丢锚时用它并扣掉距离（`reanchor successor(...)`）。根治见 P3（组 id 稳定）。
- **缓存会话打开后整页空白，只剩"回到底部"按钮**（未确认；2026-12-03）
  - 证据：b1926 03:45 ru1djA（缓存 1388 行）`settle.offset phase=land reason=firstPaint offsetAfter=5571`，之后无事件。根因未定。
  - 处理：b1927 加守卫 `timeline.viewport.blank`：落地/恢复/settle 结束/减速停止后 0.3s，视口在内容内却无可见 cell 时记录几何、先重排布局，仍空则回到底部（recovered=layout/bottom）。拿到日志后再定根因。
