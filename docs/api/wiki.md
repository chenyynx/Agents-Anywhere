# Wiki（M1 + 实时 A 切片）

Wiki 是一个由 connector 主机拥有的 markdown 文件夹。文件是唯一真源；
手机端只做浏览、编辑和本地显示，不产生第二份正本。

本期没有独立的 `/wiki` 资源：iOS 直接使用 connector 的 workspace 文件接口，
并新增了文件操作（walk/mkdir/move/trash/delete/upload）与目录监听。
实时事件只是“有变化”的提示，手机收到后仍做一次全量 walk；服务端库注册表
和 MCP 在后续里程碑。

## 复用的接口

| 接口 | 用途 |
| --- | --- |
| `POST /connectors/{id}/fs/list?root=` | 浏览目录（远端目录选择器） |
| `POST /connectors/{id}/fs/readText?root=` | 读取笔记正文，返回 `sha256` |
| `POST /connectors/{id}/fs/write?root=` | 写入正文；`ifMatch` 做乐观并发 |

`fs/write` 的 `ifMatch`：

- 64 位 sha256：文件必须仍等于该 hash；
- 空字符串：**仅创建**，文件已存在时视为不匹配；
- `null`：无条件写入（只用于非笔记场景，不做冲突判定）。

sha 不匹配或 create-only 失败时返回 **HTTP 412 Precondition Failed**：

```json
{"detail": {"code": "stale", "message": "file changed on disk (expected sha256=..., found sha256=...)"}}
```

兼容期备注：升级前的 server 把 connector 的 `stale` 错误当普通 upstream 错误，
返回 **502** 且 `detail` 是纯字符串，例如 `file changed on disk ...`、
`file already exists (create-only write)`、`file disappeared (expected sha256=...`。
客户端先按 412 判定，再按这些文案兜底。

## 新增接口

### `POST /connectors/{id}/fs/walk?root=`

递归列出文件（Wiki 用于一次拿到全库清单）。

```json
{
  "path": ".",
  "extensions": ["md"],
  "maxFiles": 20000,
  "skipHidden": true,
  "includeLinks": false,
  "includeDirs": false
}
```

返回：

```json
{
  "ok": true,
  "result": {
    "path": "/home/user/AgentsAnywhere/wiki",
    "files": [
      {
        "path": "/home/user/AgentsAnywhere/wiki/笔记/A.md",
        "relativePath": "笔记/A.md",
        "name": "A.md",
        "size": 1234,
        "modifiedMs": 1760000000000
      }
    ],
    "truncated": false
  }
}
```

- `skipHidden` 跳过 `.obsidian`、`.trash`、`.git` 等隐藏目录；
- 不跟随符号链接；`node_modules` 永远跳过；
- 达到 `maxFiles` 时返回 `truncated: true`。

两个可选字段默认都是 `false`，`false` 时服务端不会把它们放进发往 connector 的
`fs.walk` 参数，旧 connector 收到的请求与之前完全一致；响应也保持兼容——
不请求就不出现下面的新增字段。

- `includeLinks: true`：connector 从每个 `.md` 文件的原文解析 `[[...]]` 目标，
  返回的文件对象多一个 `links: [string]`。`[[目标|别名]]`、`[[目标#标题]]` 只取
  目标部分；不做存在性校验；按归一化目标去重并保留第一次出现的原始写法；
  代码块和行内代码里的 `[[...]]` 不算。分隔符按 Unicode 字素簇判断（与 iOS
  `WikiLinkParser` 一致）：组合符紧跟 `[`、`]` 或反引号时不构成分隔符。
  单文件超过 8 MB 时跳过 `links`。非 `.md` 文件或读取失败的文件没有
  `links` 键（读取失败不会让该文件从结果里消失）：

  ```json
  { "relativePath": "笔记/A.md", "links": ["另一篇笔记", "笔记/B.md"] }
  ```

- `includeDirs: true`：结果多一个 `dirs: [{path, relativePath}]`，包含空目录
  （隐藏目录与 `node_modules` 仍按上面的规则跳过；不包含 walk 根目录）：

  ```json
  { "dirs": [{ "path": "/home/user/AgentsAnywhere/wiki/空目录", "relativePath": "空目录" }] }
  ```

`links` 由 connector 从文件原文解析；Server 只透传，不改写内容。

### `POST /connectors/{id}/fs/mkdir?root=`

创建目录（含父目录）；已存在视为成功。

```json
{ "path": "笔记" }
```

### `POST /connectors/{id}/fs/move?root=`

重命名/移动文件或目录；目标必须不存在（已存在时报错，不覆盖），目标父目录
必须已存在。允许把 `.trash` 内的路径移出来，最近删除的「恢复」走这条路径。

拒绝以下情况（解析后判断）：

- 源是库根自身；
- 源不在库根之下（库外绝对路径）；
- 源是 `.trash` 目录自身；
- 目标是库根自身或位于 `.trash` 内；
- 目标不在库根之下；
- 目录被移进自己的子目录。

```json
{ "path": "A.md", "destination": "笔记/A.md" }
```

### `POST /connectors/{id}/fs/trash?root=`

把文件或目录移入库内 `.trash/`，不物理删除。

```json
{ "path": "笔记/A.md" }
```

每次删除进入一个批次目录 `.trash/<yyyyMMdd-HHmmss>/`（同一秒已有批次时用
`-2`、`-3`… 后缀），并在批次内保留原相对路径。目录整体移动，不做拍平。

返回：

```json
{
  "path": "/home/user/AgentsWiki/.trash/20261130-081500/笔记/A.md",
  "previousPath": "/home/user/AgentsWiki/笔记/A.md",
  "relativePath": "笔记/A.md",
  "batch": "20261130-081500"
}
```

旧格式（`.trash` 根下的 `时间戳-名字`）不会迁移，只在客户端读取时兼容。
客户端读取回收站时用 `fs/walk(path=".trash", skipHidden=false, includeDirs=true)`
拿到批次目录和其中的文件；`.trash` 必须先存在，客户端通常先发一次幂等的
`fs/mkdir(path=".trash")`。

每个批次目录还带一个隐藏的清单 `.trash/<batch>/.aa-trash.json`：

```json
{ "version": 1, "roots": ["笔记", "A.md"] }
```

- `roots` 记录本次删除实际移动的根路径（文件或整目录）；整目录删除在回收站里
  是一条目录条目，恢复/永久删除都是一次 `fs/move` / `fs/delete`，不再拆成子文件；
- 清单本身不是用户条目，客户端不得显示；`fs/walk` 默认 `skipHidden=true` 时
  也看不到它；
- 没有清单的旧批次（或清单损坏）按叶子文件列表展示，保持兼容；
- 上传中断留下的 `.aa-upload-*` 隐藏文件不属于回收站内容，客户端应过滤。
- iOS 打开回收站时只并发读取（最多 6 个 in-flight）最新 100 个批次的清单；
  更旧的批次按叶子列表展示，避免一次打开产生过多串行 RPC。

### `POST /connectors/{id}/fs/delete?root=`

永久删除。只接受解析后位于库内 `.trash/` 下的路径，其他路径返回错误；
文件直接删除，目录递归删除。

```json
{ "path": ".trash/20261130-081500/笔记/A.md" }
```

返回 `{ "path": "<deleted path>", "deleted": true }`。

### `POST /connectors/{id}/fs/upload?root=`

二进制分块上传（Wiki 的附件上传）。客户端按块顺序发送，每块携带已经写入的
字节数 `offset`：

```json
{
  "path": "附件/photo.jpg",
  "offset": 0,
  "dataBase64": "……",
  "eof": false,
  "overwrite": false
}
```

- 首块 `offset` 必须为 0；后续块必须等于设备上当前文件大小，否则报错；
- `offset > 0` 只允许目标文件名以 `.aa-upload-` 开头（上传会话的隐藏 sidecar）；
  对普通笔记/附件追加一律拒绝，避免按大小猜写已有文件；
- `overwrite=false` 且首块时文件已存在 → `FileExistsError`；`overwrite=true`
  时首块截断重写；
- 单块解码后最大 512 KiB，整文件最大 100 MB（超限报错并清理半成品）；
- `eof=true` 表示最后一块，返回 `{ "path": ..., "size": <当前大小>, "done": true }`。

Server 只做参数校验和转发，分块规则由 connector 执行。

## 实时变更（A 切片）

### `fs.watch`（Server → connector RPC，内部接口）

开始或续租一个库目录的监听。同一个规范化目录只保留一个 watcher；重复调用
只续租，不重复监听。

```json
{ "root": "~/AgentsAnywhere/wiki", "path": "~/AgentsAnywhere/wiki", "leaseSeconds": 90 }
```

返回 `{ "path": "<规范化绝对路径>", "watching": true, "already": false }`。
`path` 是 connector 解析后的真实目录（展开 `~`、符号链接），后续
`fs.changed` 用它标识是哪个库。`root` 必须是绝对路径或以 `~` 开头；
裸相对路径会被 `/ws-ticket` 以 422 拒绝（否则 connector 会把它拼成
`<root>/<root>`，socket 健康但永远没有提示）。

- 租约：`leaseSeconds` 默认 90，范围 30–600；超过租约没有再次 `fs.watch`
  的 watcher 由 connector 自行停止（巡检间隔 30 秒，所以实际最迟约 120 秒）。
  多 Server worker 各自续租不会互相关掉 watcher；进程崩溃后 watcher 也会
  随租约自行停止。
- `fs.unwatch` 立即停止（`{ "path": ..., "stopped": true }`）；Server 正常
  路径不依赖它，只用租约，避免 A worker 停掉 B worker 仍在用的 watcher。
- 每个 connector 最多 16 个目录 watcher；超限返回错误。
- 忽略规则与 `fs.walk` 一致：任何层级以 `.` 开头的名字、`.trash`、
  `node_modules`。原生通知由 `watchfiles`（Rust notify / inotify / FSEvents）
  提供；网络文件系统不发通知时靠手机端每 10 分钟的全量兜底。

### `fs.changed`（connector → Server 通知）

防抖 300 ms 后发送；同一窗口内的多次写入合并成一条。

```json
{
  "path": "/home/user/AgentsAnywhere/wiki",
  "root": "~/AgentsAnywhere/wiki",
  "kind": "changes",
  "paths": ["笔记/A.md", "附件/photo.jpg"],
  "count": 2,
  "at": "2026-11-30T12:00:00Z"
}
```

- `paths` 是相对 `path` 的 POSIX 路径，最多 64 条，按字典序；
- 一个窗口超过 64 条、或 watcher 自身出错（目录被移走、inotify 溢出）时，
  `kind` 为 `resync` 且 `paths` 为空——客户端必须全量重扫；
- 事件可能重复、可能丢失、没有顺序保证；它不是数据，只是提示。

### `GET /connectors/{id}/wiki/ws?root=&ticket=`

一个库的变更提示 socket。ticket 通过 `POST /ws-ticket` 获取，scope 为
`{ "wiki": true, "connectorId": "<id>", "root": "<库根>" }`；socket 连接时
`root` 必须与签发时的值逐字一致。服务端校验 connector 属于该用户。

帧：

```json
{ "type": "wiki.subscribed", "serverTime": "2026-11-30T12:00:00Z" }
{ "type": "wiki.changed", "kind": "changes", "paths": ["笔记/A.md"], "count": 1, "at": "..." }
{ "type": "keepalive", "serverTime": "2026-11-30T12:00:00Z" }
```

`wiki.subscribed` 是握手后的第一帧：客户端用它确认“socket 真的通了”，
并清空重连退避；keepalive 在客户端解码层被过滤，不承担这个作用。

- keepalive 每 15 秒一次；客户端 45 秒收不到任何帧即重连；
- 第一个客户端连上时 Server 会立即调用 `fs.watch`，之后每 30 秒续租一次；
- connector 重启会丢掉所有 watcher；Server 的定期续租发现 `already: false`
  时会给该库的所有连接补发一条 `resync`（重启期间的变化谁都没看见）；
- 客户端断开不立即 `fs.unwatch`，watcher 由租约回收；
- 旧 Server 不识别 `wiki` scope，`/ws-ticket` 会返回 422；客户端应退回
  仅“切回 tab 时刷新 + 10 分钟兜底”，不影响 Wiki 本体的读写。

## iOS 侧

- 库注册表在手机本地（`aa.wiki.vaults.v1`），记录 connector、绝对路径、
  模板和创建时间；服务端注册表在后续里程碑加入。
- 笔记列表来自一次 md-only `fs/walk`（笔记、树、搜索不再与附件共用 20k 上限）；
  附件另走一次全文件 walk，并以**笔记路径集合做差集**（笔记是权威）。因此
  `.md` 之外的 markdown 变体（`.markdown`、`.mdown`、`.mkd`）以附件形式可见、
  可预览、可删除，不会两边都消失；附件不参与笔记计数、图谱和搜索。附件 walk
  达到上限或失败时，文件树底部显示「部分文件未显示」；正文按需 `fs/readText`；
  保存带上次读取的 `sha256`。
- 删除走 `fs/trash`（批次目录 + 原相对路径）；「最近删除」按批次读取 `.trash`，
  恢复是 `fs/move`，永久删除和清空走 `fs/delete`。
- 上传按 256 KiB 块调用 `fs/upload`，先写隐藏的临时文件名，最后一块后用
  `fs/move` 改成真实文件名；中途失败不会在库里留下半个附件。失败/取消时
  清理任务在独立任务里把临时文件移入 `.trash` 后立即 `fs/delete`，不进入
  回收站列表，也不会把隐藏半成品留在库目录。
- 模板由 connector 在创建时确定性写入：目录 + 使用说明 + AGENTS.md +
  笔记模板；写入失败不会覆盖已有文件。
- 实时：只有「Wiki tab 可见 + App 前台 + 当前库存在 + 开关开着」时才订阅
  `wiki/ws`。事件按 400 ms 窗口合并后触发一次全量 `fs.walk`；重连退避
  2/4/8/16/30 秒；另有 10 分钟全量兜底。笔记页在编辑中收到与本文相关的
  外部变更时只显示顶部「设备上的文件已更新」提示，点「重新加载」才放弃
  草稿；非编辑态在本笔记变更（或 resync）时自动重读正文与反向链接
  （其他笔记的改动不重读正文，避免每次外部写入都做一遍全库链接 walk）。
  内部开关
  `aa.wiki.realtime.enabled`（无 UI，默认开）只停 socket 与兜底，不影响
  手动刷新；改动在下次 tab 可见时生效。

## 已知限制

- **旧批次幽灵行**：没有 manifest 的旧批次，若在里面删过子目录中的文件，恢复
  后其父目录可能作为空目录条目出现；新批次由 manifest 记录根路径，不再出现。
- **大小写不一致退化成叶子行**：manifest 根路径在大小写不敏感文件系统上若与
  实际返回的路径大小写不同，目录行匹配失败，该批次按叶子文件展示（可恢复，
  只是不合并为一条目录）。
- **`.aa-upload-*` 同名用户文件不可见**：该前缀保留给上传临时文件，回收站与
  扫描会隐藏同名前缀的用户文件。
- **多 alert 叠放待真机验证**：首页/领域页的分享失败、移动失败与删除失败各用
  独立 alert；SwiftUI 多 alert 同视图叠放在真机上的表现需验收。
- **批次时间时区**：批次名是 connector 本地时间、无 epoch，手机与 connector
  时区不同时显示时间会偏移（排序不受影响）。
- **清单/sidecar 常量有两份**：`.aa-trash.json` 与 `.aa-upload-` 在 connector
  （`file_ops.py`）和 iOS（`WikiFiles.swift`）各定义一次；修改任一侧必须同步
  另一侧，否则清单/清理会失配。
- **回收站列表上限**：`.trash` 的 walk 继承 20k 上限，`truncated` 时列表可能
  不全；空批次 sweep 在 truncated 时被禁止，避免误删未看到的文件。
- **manifest-only 批次清理时机**：只在 restore/purge/emptyTrash 时 sweep，单纯
  打开回收站不会写操作；sidecar 清理留下的空批次可能在下一次回收站操作前存在。
- **笔记 walk 上限**：md-only walk 仍有 20k 上限，达到时笔记列表截断且当前
  没有单独的「笔记未显示」提示（附件另有提示）。
- **大小写不敏感盘上只改大小写的重命名**：目标路径被视为已存在，重命名会失败；
  需要先改成临时名再改回目标大小写。
- **sidecar 清理是 best-effort**：上传失败/取消后的清理请求若也失败，隐藏的
  `.aa-upload-*` 可能残留在库目录；扫描与回收站都不显示，后续回收站操作会
  sweep 掉仅含 manifest/sidecar 的批次。
