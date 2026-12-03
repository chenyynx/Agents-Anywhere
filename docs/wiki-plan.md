# AA 内置 Wiki —— 实施方案（v1）

> 状态：设计定稿，按 M1 → M3 实现。默认开发线 `core`；本文件随实现更新。
>
> 记录日期：2026-11-29

## 1. 目标

AA 内置一个 Obsidian 风格的知识库：

- 库是 **connector 主机上的普通 markdown 文件夹**，agent 直接读写文件；
- iOS 端原生浏览、编辑、搜索、双链、反向链接；
- 手机保留本地镜像，可离线阅读；
- 二期通过 MCP / REST 向其他 AI 开放同一个库。

## 2. 权威模型

```
connector 主机上的库目录  = 唯一真源（agent 直接读写）
server                    = 事件与内容缓存，负责转发（M2）
iOS                       = 本地镜像 + 编辑器（GRDB）
```

- 双向写、单向判：手机写入带 `ifMatch`（sha256），文件被改过则返回 `stale`，客户端提示冲突；
- 手机不产生第二份正本；离线时一期只读；
- 模板由 connector 确定性写入，不依赖 agent。

## 3. 复用的现有能力

`connector/connector/local/file_ops.py` 已有：

- `fs.readDir`：列目录（500 条上限）
- `fs.readText`：读文本，返回 `sha256`
- `fs.writeFile`：写文本，`ifMatch` 冲突检测（`StaleFileError` → `stale`）

新增（M1）：

- `fs.walk`：递归扫描，返回 md 文件清单（相对路径、size、mtime）；跳过隐藏目录与 `.trash`；
- `fs.move`：重命名/移动，不覆盖；
- `fs.trash`：移入库内 `.trash/`，不物理删除。

Server 新增对应薄接口：

- `POST /connectors/{id}/fs/walk?root=`
- `POST /connectors/{id}/fs/move?root=`
- `POST /connectors/{id}/fs/trash?root=`

## 4. 分期

### M1：可用的本机 Wiki（iOS + connector/server 文件接口）

- iOS 库注册表（本地 UserDefaults）：设备、路径、名称、模板；
- 新增库：远程目录浏览器选设备与路径 → connector 写模板 → 跳转新会话 + 预填；
- 笔记列表：`fs.walk` + 本地 GRDB 镜像；
- 笔记页：阅读（Textual）、编辑（保存走 `fs.writeFile` + `ifMatch`）；
- 新建笔记；重命名/删除（`fs.move` / `fs.trash`）；
- 首次引导 + 「了解 Wiki」入口。

### M2：实时与多端

**A 切片（已实现，待部署 + 真机）**：只推“有变化”的提示，不做增量正文。

- connector：`watchfiles` 原生监听 + 300ms 防抖 + 租约（90s，30s 续租）
  + 忽略 `.trash`/隐藏名/`node_modules`；超过 64 条或 watcher 出错发
  `resync`；
- server：`WikiWatchBroker`（Redis pubsub 跨 worker）+ `/connectors/{id}/wiki/ws`
  + `wiki` ticket scope；`fs.changed` 只做 fanout，不落库；
- iOS：tab 可见/前台才订阅，400ms 合并后全量 `fs.walk`，重连退避
  2s→30s，10 分钟兜底；编辑中只提示不覆盖草稿；开关
  `aa.wiki.realtime.enabled` 默认开。

**后续 B 切片**：

- 离线写队列 + 冲突三选一；
- 服务端库注册表（跨设备可见）；
- 增量正文同步（当前每次全量 walk；文件数到数千时再评估）。

### M3：对外开放

- 远端 MCP（Streamable HTTP）+ stdio 包；
- REST + OpenAPI 兜底；
- token scope（read / write / persona）、审计日志。

细化方案见 [`docs/wiki-mcp-plan.md`](wiki-mcp-plan.md)（2026-12-02；协议基线 MCP 2026-07-28，搜索在 connector 本地 FTS5 索引，客户端不做搜索 UI；能力按 MCP resource 拆分，iCtrl 等后续能力复用同一授权层）。

## 5. iOS 结构

```
Models/Wiki/        WikiLinkParser、WikiVault、WikiNote、WikiModel、
                    WikiTree、WikiFrontmatter
Repositories/Wiki/  WikiDatabase（GRDB 镜像）、WikiClient（connector fs API）
Views/Wiki/         WikiRootView、WikiHomeScreen、WikiDomainScreen、
                    WikiNoteScreen（阅读+原位编辑）、WikiMenus、
                    WikiCreateFlowView、WikiMarkdownView
```

改 `ShellTabsView.swift` 的 `.wiki` 分支；不动聊天/时间线。

## 6. UI 规格

全部使用 AA 现有 token，不引入第二套视觉：

- 纸张底 `SettingsStyle.background`；白卡 `SettingsStyle.card`；发丝线
  `SettingsStyle.hairline`；文字 ink/secondary/header 同 SettingsStyle；
- 主 accent = `AppTheme.claudeTerracotta`（双链、选中、进度、当前库）；
  分类色只用于图标方和浅色底：蓝 = 笔记/关于我、绿 = 模板/已同步、
  琥珀 = 随手记；不做大面积填充，也不用紫色渐变；
- 字体 = `SettingsStyle.text`（Anthropic Sans），标题 24–28pt semibold，
  列表 17pt、副标题 13pt、正文 15pt；
- 卡片圆角 `SettingsStyle.cardRadius`（28），页面 inset 16，行高 ≥52pt；
- 主操作 = AA 深色玻璃胶囊（`AppTheme.sidebarProminentFill` tint）；返回/关闭
  为 44pt 玻璃圆钮；内容面保持平面，不手绘玻璃；
- 引导 + 创建一条两步流：第 1 步说明 + 可点演示卡；第 2 步模板是横向滑动
  卡片（300×164，scrollTransition 缩放/淡出，选中抬起），下方位置卡；
- 笔记列表：每个文件夹一张白卡，卡内 52pt 行；不是设备页的逐行卡片；
- 笔记页：一张白卡承载 markdown，链接 terracotta；编辑在同一张卡内；
- 空态：三张纸的静止叠放 + 标题 + 创建按钮；
- 渲染复用 Textual + `MarkdownBlockSnapshot.split`；Wiki 只加 wikilink
  预处理、链接路由、图片 loader、整篇缓存。

## 7. 创建流程

0. 首次打开 Wiki tab = 引导与创建合为一条两步流：第 1 步介绍 + 交互演示，
   第 2 步选模板和位置；进度点在底部，第 2 步可返回第 1 步。
1. 模板选择（无名称、无推荐、无默认）：
   - 收件箱 / 笔记 / 附件（附使用说明与 3 个模板）
   - 收件箱 / 笔记 / 附件 / 关于我（自我档案）
   - raw / 三类笔记 / Index / Log
   - 不生成模板，创建空库
2. 选择位置（默认 `~/AgentsAnywhere/wiki`，可远程浏览更改）；
3. connector 建目录、写模板（幂等，不覆盖）；
4. 成功后切 Chat tab 新会话页，输入框预填（可编辑、不自动发送；已有草稿不覆盖）；
5. 重复创建按 device+path 幂等。

## 8. 模板

- 简单结构：`使用说明.md`、`AGENTS.md`、`收件箱/`、`笔记/`、`附件/`、`模板/`、`Index.md`；
- 「关于我」：00-索引、01-我是谁、02-时间线、03-性格与价值观、04-思维与决策、05-表达风格、06-品味与偏好、07-关系、08-问答、09-目标、素材/；
- 参考 `baobach/llm-wiki-vault`（MIT，可改写并保留声明）；`jason-effi-lab/karpathy-llm-wiki-vault` 只参考结构。

## 9. 访谈文案规则

- 朋友口吻、陈述句、不用问号、不用「吗」「呢」「咱们」；
- 已有称呼 →「重新认识一下。我知道你叫 X，这次想多了解一些」；无称呼 →「认识一下，从「01 我是谁」开始」；
- 每轮 ≤3 问；先事实后偏好观点；可跳过；不评价不诊断；每篇完成复述并更新 00-索引。

## 10. 性能与验收

- 首屏列表 <2s；1000 篇清单 <10s；后台索引 <60s；
- 首次同步不阻塞会话：连接器扫描/哈希不在事件循环；server 独立队列；iOS 独立 GRDB；
- 会话消息 p95 不比基线差 10%；tab 切换中位 ≤120ms；
- 全流程：新建库 → agent 写一篇 → app 看到 → app 改一篇 → 文件内容一致；杀 app 重开仍在。

## 11. 风险与回滚

- 目录失效：库列表标红，提示重新选择；
- 冲突：`ifMatch` 失败返回 stale，客户端三选一（服务器版 / 我的 / 都留）；
- 回滚：`.wiki` 分支恢复 `PlaceholderTabPage`；新增接口无调用方即无影响。

## 12. 实施状态（2026-11-29）

已完成：

- connector：`fs.walk` / `fs.mkdir` / `fs.move` / `fs.trash`，`fs.writeFile` 的
  `ifMatch=""` 改为 create-only；`tests/test_file_ops.py` 10 passed；
- server：四个薄接口 + 请求模型 + 转发测试（passed）；
- iOS：文件接口 DTO/API/service；`Models/Wiki`、`Repositories/Wiki`、
  `Views/Wiki`；页面（库首页领域卡 / 领域折叠树 / 笔记整页阅读+原位编辑）、
  模板、创建后跳新会话并在输入框预填；首次引导与创建合并为同一条两步流
  （介绍/演示 → 模板+位置，进度点、返回、Reduce Motion）；
- 本地化：新增的 `String(localized:)` 键都有 zh-Hans；
- `aa-ios-check`：26 个变更文件通过。
- UI 第七版（2026-11-29，按 Claude 官方插画参考重做）：新增
  `Views/Wiki/WikiIllustrations.swift`——带标签页的文件夹轮廓、折角纸页、
  陶土封蜡；模板卡改成文件夹本身（标签页放序号，卡内是真目录清单），
  首次引导改成「文件夹托着一张纸」的实物演示（我写/Agent 写、光标、
  封蜡盖章），空状态改成文件夹插画 + 居中标题 + 编号步骤卡 + 蓝色
  下划线链接；位置表单去掉图标块，路径用等宽字体、设备行带在线点。
  文件夹与纸页用受光渐变，封蜡落在折角上。
- 第十四版（2026-11-29）：创建后三页全量重做——笔记列表改成一张库索引纸（masthead 计数 + 文件夹分组 + 单行笔记），去掉白卡分组、彩色图标和统计胶囊；库列表改平面文件夹行 + 底部黑胶囊/蓝链接；笔记页改路径面包屑 + 纸页（启用纸纹）；同时修复：扫描 `CancellationError` 被当错误弹原样 Swift 文案、创建后切回 tab 因 `hasLoadedOnce=false` 不重扫、根目录 section 显示成「笔记」。
- 第十五版（2026-11-29，操作方式重做）：新建改成一张空白笔记页（标题 + 文件夹菜单 + 正文，一次写入完成创建，取消有放弃确认）；长按文件夹分组可在该文件夹新建笔记，长按笔记行有「新建到同文件夹 / 重命名 / 移到废纸篓」；笔记列表标题变成带 chevron 的库切换入口（一点进库列表），右上角只留新建按钮，去掉「…」菜单；笔记页底部加「编辑」黑胶囊，编辑页改成全屏 + 键盘上方取消/保存，保存失败留在编辑页显示原因（此前先 dismiss 会丢草稿）；创建完成后直接落到笔记页阅读。
- 第十三版（2026-11-29）：合并其他 AI 的质感增强包——新增 `WikiPaperMaterial.swift`（固定种子纸纹、`WikiFolderSurface` 受光/凹槽/双层影、`WikiFoldFlap`、`WikiPageEdge`、`WikiFolderPressStyle`/`WikiIndexCardLift`）；`WikiIllustrations.swift` 整文件替换（封蜡径向受光+压痕、纸页环境遮蔽+视差呼吸、干湿墨字迹、连续曲率圆角、标签页 S 形斜肩）；`WikiCreateFlowView.swift` 整文件替换（模板卡选中抬起 3pt、笔尖 `WikiPenNib`、盖章 keyframe 压纸、目录逐行 spring）；位置卡再缩（行 54、padding 18/8）；对方未编译，待 CI 验证。
- 第十六版（2026-11-29，浏览与阅读重做）：根页改为 2 列圆角正方形领域文件夹卡（`WikiFolderSurface`，官方 folder 图标 + 子树篇数 + 子文件夹数/最近修改）+ 底部「散页」宽卡；库切换改成标题上的系统菜单（当前库打勾、新建/了解、移除库二级菜单 + 确认，删除库列表页）；领域页改成折叠树（默认收起、按库持久化展开、官方 `anthropicon.caretRight` 旋转 90°、14pt 缩进 + 发丝引导线、子树计数、展开/收起全部、文件夹长按新建）；右上角 ⋯ 菜单统一排序（名称/修改时间升降）、刷新、新建笔记；笔记页整页铺纸（`WikiPaperPage`）、去掉卡片和编辑 FAB，默认阅读、点正文原位进入源码编辑，完成/取消进导航栏，删除底部保存条；frontmatter 在阅读态折叠为只读属性块；`refresh` 按 vaultID 丢弃迟到结果；新增 `WikiTree`/`WikiFrontmatter` 与单测。性能：根页不再渲染 363 行平铺列表；领域树用 LazyVStack，树/计数/直接笔记全部走 `WikiModel` 按 scan 缓存的节点（不在 body 里重建/排序）；搜索结果 LazyVStack；大纸面关闭 grain Canvas（避免离屏 body 重算时画巨大纹理）；切回 tab 的整库重扫加 10s 新鲜窗口（下拉/⋯/重试仍强制扫）。对应 2026-11-26「离屏设备页每次 panes 变化全量重建」与 2026-11-27「页面常驻壳」两条 Bug 的教训。待 CI 与真机验证（切 tab `shell.tabs.frame` 中位 ≤120ms、聊天流式时无 Wiki 离屏 hitches）。
- 第十二版（2026-11-29）：位置卡去掉图标（pp：「算了 去掉图标」）、卡片内不用等宽（路径改正文族 15.5）、圆角 20→28（pp：「太方」）；透明底 + 0.75pt 单发丝线勾边保留。
- 第十一版（2026-11-29）：位置卡改成「透明底 + 单条 0.75pt 发丝线勾边」，三行都带官方图标（desktopcomputer / folder / tag），图标统一 `text300` + 中性 chip 底，不按语义分色；不填充、不投影；行内分隔线从文字列（60）开始。
- 第十版（2026-11-29）：①步骤卡/位置卡的 1pt 描边被 pp 判「太粗」→ 回退到代码块同款 1 物理像素（`ChatPalette.codeCardBorder` / `1 / UIScreen.main.scale`）；②位置区「白卡 + 米色标签带」被判「太丑了…不要用白卡片了」→ 改成平面行（label 左、值右）+ 中间一条 44 高的米色路径条（folder glyph + mono 13.5），无卡片、无描边；
- 第八版（按 pp 对三页截图的逐条反馈）：模板卡从「白卡 + 淡色标签」改成
  米色文件夹 + 白色索引卡（内容写在纸上）、序号印在标签页，卡片 228×208；位置从
  平铺表单改成白色卡片 + 米色设备标签带；空态文件夹插画缩小到 0.8，
  加受光渐变、折角、手写字迹（入场时自己写完）、封蜡盖章和纸页呼吸；
  步骤卡换成代码块同款发丝线（`ChatPalette.codeCardBorder` / 1 物理像素）、
  步骤标题改 secondary；演示文案从「项目 A 周会」改成读书笔记（海边的
  卡夫卡），并收掉底部被拉长的批注竖线；全局文案去工作腔。

2026-11-30 分支现状（feat/wiki，均未编译；该分支 push 不触发 iOS CI，需 workflow_dispatch）：反向链接 v1（`WikiGraphData.inboundNodes` + 笔记页底部「链接到这里」）；B1 本地镜像（GRDB）——每库一个 `wiki-<vaultID>.sqlite`，位于按账号 `scopeKey` 分目录的 `AgentsAnywhere/WikiMirror/v1/`（note/attachment/directory/meta；附件或笔记 walk 截断时不删旧行），scan 单事务对账（`scan_token`），正文后台补齐（根层优先、4 条/批、单篇 ≤1 MB、二进制跳过；连续 4 次读取失败视为离线停本轮），打开笔记先读镜像再网络刷新，离线只读并显示「离线 · 显示本地缓存」/「缓存副本 · 只读」；回退开关 `aa.wiki.mirror.enabled` 在启动时读取（默认开，改后需重启，App 内暂无入口）；`Repositories/Wiki/WikiMirrorStore.swift` + `WikiMirrorStoreTests`。

未完成（按后续里程碑）：

- connector watcher + server 事件推送 + 手机增量同步（A 切片；当前靠切回 tab 时重扫）；
- 离线写队列 + 写冲突三选一（B2）；
- 全文搜索（pp 2026-11-30 明确不做）；
- 纯手机本地库；
- MCP / REST。
- iOS 尚未编译：本机没有 Swift/Xcode 工具链，需 CI 或真机验证。
