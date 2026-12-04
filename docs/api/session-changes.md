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

- `scope=branch`（v1 只支持这一个值）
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

### 安全

Connector 的 `git.diff` 是本地 RPC 白名单方法，只跑
`rev-parse` / `merge-base` / `diff` / `ls-files` 四个子命令；参数以 argv 数组
传入、不经 shell；`base`/`head` 先过 revision 正则，服务端还会校验会话归属、
connector 在线和 `cwd`。命令不写 index、不 commit、不改工作区
（`GIT_OPTIONAL_LOCKS=0`）。

`fs.cumulativeDiff` 同样是本地 RPC 白名单方法：只读工作区内的常规文件
（`O_NONBLOCK` + `fstat`，FIFO/设备/越界符号链接直接跳过），单文件读取上限
2 MiB，patch 总量 2 MiB、最多 500 文件；编辑链只作为字符串匹配使用，不执行
任何命令，也不写文件。请求里的 old/new 片段总量限制为 2 MiB 字符；connector
的 WebSocket 入站帧上限显式设为 32 MiB（库默认 1 MiB，低于该请求）。
