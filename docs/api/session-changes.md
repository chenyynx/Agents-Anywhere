# Session changes（回合变更摘要）

两件事，别混：

1. **回合胶囊**：timeline 行里的 `content.lineStat`，connector 在每个
   `file_change` 工具行上归一化写入，客户端按 turn 求和。它回答「这一轮工具
   调用改了多少行」，运行中的回合不显示。
2. **Changes 页**：`GET /api/v2/sessions/{sessionId}/changes`，读会话工作区的
   git 分支 diff。它回答官方 `DiffComparison { base, head }` 的问题，范围比
   胶囊大。文件不在任何 Git 仓库时（例如 `~/.claude` 下的记忆文件），页面
   会从 timeline 的编辑链重建一份累计 diff；重建不了的文件回退为逐次编辑
   的拼接 diff。

## `content.lineStat`

由 connector 生成，随现有 timeline item 的 `content` 上行，server 不解析：

```jsonc
// 可精确计数
"lineStat": { "addedLineCount": 12, "removedLineCount": 3 }
// 改了文件但行数不可知（如无正文的 delete、NotebookEdit 且无补丁）
"lineStat": { "uncounted": true }
// 官方跳过项（失败调用；Write 覆盖已有文件，fileWriteKind == update）
"lineStat": { "skipped": true }
```

旧 connector 不写这个字段；客户端没有任何一行 `lineStat` 时不显示胶囊，不
猜测。未跟踪文件、bash 命令产生的改动**不**计入胶囊（对齐官方口径）。
Claude 历史回放从 transcript 的 `toolUseResult.structuredPatch` / `type`
取权威计数；DSH 从上下文化 diff 用 LCS 计数；Codex 解析 `*** Begin Patch`。

## `GET /sessions/{sessionId}/changes`

查询参数：

- `scope=branch`（默认）或 `scope=commit`（M4a，见下节）
- `base`（可选，revision；缺省时 connector 优先取集成分支 `origin/core`，
  其次 `origin/main`/`origin/master` 的 merge-base；这些分支都不存在时回退
  到上游分支，最后取 `HEAD`。只要存在上述集成分支，分支已 push、upstream
  就是自己时也不会退化成只看未提交改动；仓库还没有第一个提交时用空树，
  文件按新增列出）
- `head`（可选，revision；缺省时比较 worktree，并额外把未跟踪文件作为新增
  文件列出）

响应是 connector RPC envelope：

```jsonc
{
  "ok": true,
  "result": {
    "isGit": true,
    "root": "/repo",
    "base": "abc123",
    "head": null,
    "files": [{
      "path": "src/a.ts",
      "oldPath": null,
      "status": "modified",        // added | deleted | modified | renamed
      "added": 2, "removed": 1,
      "binary": false,
      "patch": "diff --git a/src/a.ts b/src/a.ts\n...",
      "truncated": false
    }],
    "fileCount": 1,
    "truncated": false
  }
}
```

`patch` 是标准 unified diff（`TimelineDiff` 直接解析）。上限：被跟踪 diff
与未跟踪文件的合成 patch 共享 2 MiB 预算（未跟踪部分也计入），总共最多
500 个文件，单文件 patch 256 KB 截断；连接器超预算时停止追加并置
`truncated: true`。服务端再校验文件数和序列化体积（14 MiB，低于 WebSocket
16 MiB 帧上限）。
未跟踪文件只读取常规文件：FIFO/设备/套接字与符号链接环会跳过；指向工作区
外的符号链接不会读取。

### 非 Git 文件

会话 cwd 不是仓库、但编辑的文件在某个 worktree 里时，server 把最近的
`file_change` 路径随 `git.diff` 传给 connector，由它在工作区内找到拥有这些
文件的仓库（worktree 的 `.git` 是文件，也接受）。如果会话同时编辑了仓库内和
仓库外文件，找到仓库后页面按仓库范围显示，仓库外的文件不混入；仓库外的文件
单独出现在非 Git 会话中。

文件不在任何仓库时（记忆文件、临时笔记），server 先调用 connector 的
`fs.cumulativeDiff`：connector 读当前文件，按 `old_string`/`new_string`
倒序撤销本次会话的 Edit，得到会话前的内容，再生成一份累计 unified diff。
只有 Edit 链（以及首次 Write/create）能重建；Write 覆盖、delete、二进制、
片段不唯一、以及**会打断逆向链**的外部改动逐文件回退。能逆向成功的外部改动
会被并入会话前基线，页面只显示会话内的编辑。单文件超过 20,000 行、请求中的
编辑片段超过 2 MiB 字符、或文件变更行超过 501 行时不做累计重建，直接走拼接
并把 `truncated` 置 true。Write 覆盖没有可重建的改前内容，拼接回退也不会把
它的完整新内容伪装成「新增文件」；该文件在该回退下不显示。两种情况都返回
同一 `files` 结构：

- 重建成功：`isGit: true`、`base: "turn"`、`source: "cumulative"`
- 逐文件回退：`isGit: true`、`base: "turn"`、`source: "turn"`；同一路径的
  多次编辑用 `diff --git` 分隔拼接，行数是各次之和
- 没有任何可显示文件：`isGit: false` 和空列表，不是错误

合成 payload 的 `isGit` 置 true 只是为了让只看该字段的旧客户端渲染文件
列表；来源以 `source` 为准。设置环境变量
`AGENT_SERVER_CHANGES_CUMULATIVE=0` 可直接跳过重建、只走拼接回退。

## Scope 菜单（M4a，对齐官方 `DiffScopeStore` / `ScopeMenu`）

`GET /sessions/{sessionId}/changes/scopes` 代理 connector 的只读 `git.scopes`，
仓库解析和 `/changes` 完全相同（会话 cwd，必要时用 timeline 的 file_change
路径找 cwd 下的 worktree）。响应：

```jsonc
{ "ok": true, "result": {
  "supported": true,                 // 旧 connector（无 git.scopes）为 false，其余字段缺省
  "isGit": true, "root": "/repo",
  "branch": "feat/x", "head": "<sha>", "upstream": "origin/feat/x",
  "base": "<fork sha>", "baseRef": "origin/core",
  "options": [
    {"id": "all", "source": "pushedCommitsAndOwnEdits", "base": "<fork>", "head": null},
    {"id": "ownEdits", "source": "ownEdits", "base": "HEAD", "head": null},
    {"id": "pushedCommits", "source": "pushedCommits", "base": "<upstream fork>", "head": "<upstream sha>"}
  ],
  "commits": [{"sha": "…", "shortSha": "…", "subject": "…", "authorTime": "ISO8601", "parents": ["…"]}],
  "commitsTruncated": false,
  "refs": [{"name": "origin/core", "sha": "…", "kind": "remote"}], "refsTruncated": false
}}
```

映射（**推断**，官方只给出 source 名，没有 git 语义；已在真实仓库上核对过
返回形状）：

| option | base..head | 说明 |
| --- | --- | --- |
| `all`（默认） | 集成分支 fork 点 .. worktree（含未跟踪） | 就是 `/changes` 不带 base 的默认值；含尚未推送的本地提交 |
| `ownEdits` | `HEAD` .. worktree（含未跟踪） | 已在集成分支上时与 `all` 相同，不重复列出 |
| `pushedCommits` | `merge-base(集成分支, upstream)` .. upstream 的 sha | 只在找到集成分支（origin/core/main/master）时列出；以 upstream 而不是 HEAD 求 fork 点：本地 rebase/merge 了新 core、或 upstream 本身就是集成分支时都不会混进别人的提交；起点等于 upstream（没推送任何东西）时不列出；前半段任一步失败或超时时整个菜单降级为只有默认 `all`（base=null），不返回 502 |
| commit | `<sha>^` .. `<sha>`（第一父提交） | `scope=commit&commit=<40/64 位 sha>` |

客户端只原样回传 option 里的 `base`/`head`，不自己拼 revision；upstream 一律以
sha 回传，`upstream` 名字只用于显示（分支名可含 `+`、`#`、中文等正则不收的
字符）。`commits` 是 `<fork 点>..HEAD`，`--no-merges --no-show-signature`，sha
必须是 40/64 位十六进制，最多 50 个（`commitsTruncated`），因此根提交和合并
提交不会出现在列表里；`refs` 最多 50 个、过滤 `*/HEAD`，当前 UI 未使用（为“选择 base 分支”预留）。
列表命令失败只把对应 `*Truncated` 置 true，不让整个请求失败。connector 整个
调用有 12 s 总预算（每条 git 命令 ≤5 s），低于 server 的 20 s RPC 超时；预算
用完时 commits/refs 降级为空并标记截断。

`scope=commit`：`commit` 必须是完整的 40/64 位小写十六进制 SHA（不收缩写，避免被
十六进制命名的分支遮蔽）；不能同时传 `base`/`head`
（422）；非 Git 会话不做 timeline 重建，原样返回 connector 结果；响应额外带
`scope: "commit"`、`commit`。`base`/`head`/`commit` 服务端先过 revision 正则，
connector 再校验一次。

降级：旧 connector 报 `unsupported connector method` 时 scopes 返回
`{supported:false}`；旧 server 对 scopes 回 404，iOS 同样当作不支持；两种
情况下 iOS 隐藏菜单，保留原来的 branch 视图。非 Git 会话（`source`
为 cumulative/turn）不显示菜单。M4b（仓库外 turn 文件并入、本回合 scope）
不在此范围。iOS 在某个 scope 读取失败时仍保留标题菜单，失败页另有“回到全部
变更”；scopes 首次读取失败时，失败页的重试会重新拉菜单。

### 安全

Connector 的 `git.diff` 是本地 RPC 白名单方法，只跑
`rev-parse` / `merge-base` / `diff` / `ls-files` 四个子命令（`git.scopes` 另加
只读的 `symbolic-ref` / `for-each-ref` / `log` / `status`，输出都有字节上限）；参数以 argv 数组
传入、不经 shell；`base`/`head` 先过 revision 正则，服务端还会校验会话归属、
connector 在线和 `cwd`。命令不写 index、不 commit、不改工作区
（`GIT_OPTIONAL_LOCKS=0`）。

`fs.cumulativeDiff` 同样是本地 RPC 白名单方法：只读工作区内的常规文件
（`O_NONBLOCK` + `fstat`，FIFO/设备/越界符号链接直接跳过），单文件读取上限
2 MiB，patch 总量 2 MiB、最多 500 文件；编辑链只作为字符串匹配使用，不执行
任何命令，也不写文件。请求里的 old/new 片段总量限制为 2 MiB 字符；connector
的 WebSocket 入站帧上限显式设为 32 MiB（库默认 1 MiB，低于该请求）。
