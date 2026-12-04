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
文件的仓库（worktree 的 `.git` 是文件，也接受）。会话同时编辑了仓库内和仓库外
文件时，仓库外的文件按下面「仓库外的文件（M4b 第一部分）」并入仓库页面。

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

### 仓库外的文件（M4b 第一部分）

仓库会话里，本会话编辑过、但该仓库的 `git diff` 永远显示不了的文件（例如 cwd
是仓库、编辑的是仓库外的记忆文件/笔记）以前不出现在页面里，于是胶囊有计数、
页面却是 0 个文件。现在 worktree 视图（`scope=branch` 且不带 `head`：菜单的
`all` 与 `ownEdits`，以及不带参数的默认请求）会把它们并入：

1. server 从 timeline 取本会话已落定的 `file_change` 路径（与回退路径同一过滤：
   失败、synthetic、运行中的行不算；规范化同 `_canonical_path`），随
   `git.diff` 以 `classifyPaths` 传给 connector。每行先读 `changes[]`；
   `changes[]` 为空或缺失时退到单文件形状 `content.path`(+`patch`/`diff`)。
   这与胶囊的 `collectFiles` **不完全相同**：胶囊取 `content.path` 与
   `changes[].path` 的并集，若某行两者指向不同文件，胶囊会多算一个，页面不会
   显示它。server 不取并集，是因为该行的 `patch`/`diff` 属于 `changes[]`，给
   `content.path` 单独列一项只能是没有 diff 的空条目（或把同一次编辑读两遍）；
   已知产生方（Claude、Codex）两者一致（推断，未在线上数据核实）。
   上限：最多 500 个；从**最新**的行往前取，满 500 个或 256 KiB 时丢掉的是最早
   编辑的文件（保留的按各文件最后一次编辑的先后排列）；单条超过 4096 字符的
   跳过（不可能是文件名）；`.git` 目录里的路径不作候选；编码后总计不超过
   256 KiB（开关打开时 `paths` 同样限 4096 字符/条、256 KiB 总计），因此一次
   `git.diff` 请求远低于旧 connector 1 MiB 的入站帧。超出数量或总量时多出的
   不发，并置 `outsideIncomplete`（见第 5 条）。
   同时传 `classifyBudgetSeconds`：本请求 25 秒预算（第 6 条）的剩余减 1 秒。
2. connector 找到仓库后回 `outsidePaths`：原样回显该仓库页面显示不了的路径。
   - 只回普通文件（跟随符号链接后）和尚不存在的路径（已删除的文件仍有编辑记录）；
     目录、FIFO、socket、设备文件既不问 git，也不回显。
   - 先 `resolve()`（折叠符号链接和 `..`），再从文件所在目录逐级向上按文件系统
     身份（`stat` 的 `st_dev/st_ino`，不是字符串前缀）找仓库根；途中遇到**有效**
     的 `.git`（目录里有 `HEAD`；或 `.git` 文件以 `gitdir:` 开头且指向存在的
     目录）记为「嵌套」；路径在任何 `.git` 目录里（git 自己的数据）两边都不算，
     既不并入也不回显；一直到 `/` 都没遇到仓库则在仓库外（含同一仓库的其他
     worktree）。空的 `.git/`、`gitdir:` 指向不存在目录的 `.git` 文件不算签出。
     NTFS/APFS 这类大小写不敏感的平台上 `.GIT` 也按 `.git` 处理。
   - 落在仓库路径下的候选（判为「仓库内」时只限**存在**的；判为「嵌套」的不论
     是否存在）再交给 git 本身判断：一次只读的
     `git --literal-pathspecs ls-files -z --cached --others --exclude-standard
     -- <路径…>`（字面路径，`*`/`:` 不当通配；按 64 KiB 分批）。git 列出的
     （已跟踪，或未跟踪且未忽略——正是页面能显示的）一律属于仓库，即使上面有
     嵌套 `.git`（已跟踪目录里后来 `git init` 的情况）；判为「嵌套」且 git 不列
     的属于仓库外；路径在仓库里、git 不列、且文件存在的，是被 `.gitignore`
     忽略的文件，git 永远不显示，也并入，并另列在 `outsideIgnored`（第 4 条）；
     不存在的保持在仓库一侧（已删除的已跟踪文件照常作为删除显示在 git 页里）。
     「仓库内」且不存在的候选不论 git 怎么回答结果都一样，所以不去问 git：否则
     一个已删除、但仍在 index 里的目录（例如会话 `rm -rf big/` 后某行写的是
     `big`）会让 `ls-files` 列出它下面的全部条目、撞上 1 MB 截断，使同一批里
     被忽略的文件也分不出来。
   - git 的输出超过 1 MB 被截断时，按「git 没能回答」处理（不能因为列表被截断
     就把后面的已跟踪文件当成被忽略）。git 没能回答（超时、出错、输出截断）时
     退回只按上面的遍历判断，并回 `classifyIncomplete: true`。
   - macOS/Windows（默认卷大小写不敏感，APFS 还不区分 NFC/NFD）上，仓库内、
     git 没列出、但文件存在的候选，再按磁盘上实际存储的写法（逐级 `listdir`，
     按 casefold + NFC 比较）问一次 git，并按同样的规则比对 git 的输出；这样
     `README.md` 打开的其实是已跟踪的 `Readme.md` 时不会被当成被忽略的文件
     重复显示。Linux 上按字节比较，不做这一步（Linux 上大小写不敏感的挂载，
     如 vfat/SMB/ext4 casefold，不在此列）。
   - 整个分类的预算是 min(5 秒, server 传来的剩余预算 − connector 处理
     `git.diff` 本身已用的时间)；剩余不足 0.2 秒时不分类，回空的
     `outsidePaths` 和 `classifyIncomplete`。没有 `classifyBudgetSeconds`
     （旧 server）或值不是有限数字时用 5 秒。超时或超出数量/总量
     （500 条、总计 256 Ki 字符）时其余留在仓库一侧，同样回
     `classifyIncomplete`；单条超过 4096 字符或含 NUL 的路径不可能是文件名，
     直接丢弃，也回 `classifyIncomplete`（server 已先滤掉超长路径，正常请求
     不会走到这里）。
   - 同一个文件的多种写法（`~/n.md` 与 `/home/u/n.md`、经符号链接的父目录、
     大小写不同、仓库内指向它的符号链接）按文件身份归并：`outsidePaths` 只回
     第一种写法，其余写法放在 `outsideAliases: {写法: outsidePaths 里的那一个}`。
     每个别名都要重复一次主写法，所以 `outsideAliases` 的值总计不超过
     256 Ki 字符；超出的写法不回（留在仓库一侧），并回 `classifyIncomplete`。
     这样分类相关的键合计约 1 MiB 以内，connector→server 的帧不会因为同一个
     长路径的几百种写法而越过 16 MiB。
   - 仓库内指向仓库外的符号链接文件按目标算，属于仓库外。只做 `stat`/`lstat`、
     （大小写不敏感平台上）`listdir`、读 `.git` 文件的 `gitdir:` 行和上面那条
     `ls-files`，不读任何文件内容；无法解析的路径（符号链接环）留在仓库一侧，
     即维持旧行为。
3. server 只接受自己发出去的路径（`outsideAliases` 的两端、`outsideIgnored`
   也必须是），对它们走与非 Git 会话相同的路径：`fs.cumulativeDiff` 累计重建，
   失败逐文件回退为拼接 diff。别名组显示为组里字面上位于会话 cwd 下的那种写法
   （没有就用 connector 给的那一个），各写法的编辑合成一条链。
   `fs.cumulativeDiff` 只读 cwd 内的文件，所以**字面上不在 cwd 下**的文件
   （`~/…`、其他目录）不进重建链，链为空时不发这次 RPC，直接拼接。
4. 这些文件追加在 git 文件之后，每个带新字段：

```jsonc
{ "path": "/home/u/.claude/projects/x/memory/note.md", /* 其余同上 */
  "source": "cumulative",   // 或 "turn"（逐次编辑拼接回退）
  "outsideRepo": true,      // 不来自仓库的 git diff
  "ignored": true }         // 仅当文件在仓库目录里、但被 .gitignore 忽略
```

   - `outsideRepo: true` 的含义是「这一项不来自仓库的 `git diff`」，并入项都带
     （保持与第一部分既定契约兼容）。真正在仓库外的文件只带它；在仓库目录里、
     被 `.gitignore` 忽略的文件（`.env`、被忽略的 `dist/`）**另带**
     `ignored: true`。iOS 第二部分做标识时：有 `ignored` 显示「被忽略的文件」
     之类，没有才显示「仓库外」，不要只看 `outsideRepo` 就写「仓库外」。
     嵌套仓库（子模块、仓库里的另一个签出）里的文件不带 `ignored`，它们确实属于
     另一个仓库。
   - 被忽略的文件默认**不隐藏**，包括 `.env*`、`*.pem`、`*.key` 这类可能含
     密钥的文件：它们是本会话自己编辑的，编辑内容（Edit 的 old/new、Write 的
     正文）已经在聊天 timeline 里显示过，页面新增的主要是累计重建读出的 3 行
     上下文。是否默认隐藏或折叠这类文件是**待定的产品决定**，留给 iOS 第二部分
     （有 `ignored` 字段即可在客户端决定，server 不必改）。
   - git 文件不带这些字段；payload 级字段不变（`isGit: true`、`root`/`base`
     是仓库的，**没有** payload 级 `source`，因此 scope 菜单照常显示）。去重按
     绝对路径：git 文件的 `root` + 相对路径（以及 `oldPath`）先占位，同一文件
     的并入项丢弃；connector 一侧又按 git 自己的列表判定（大小写不敏感平台上
     含按磁盘写法的复查），所以同一文件不会出现两次。
5. 不完整的语义。`truncated` 只表示 **git 页面本身**被截断（iOS 显示「变更过多，
   仅显示前面这些文件」），并入永远不改它。仓库外部分另有两个 payload 级标志，
   不适用时不带这两个键：
   - `outsideIncomplete: true`——仓库外部分**可能**不完整：要么 server 已知有
     仓库外文件没放进页面，要么没能判断完全部候选（这时未必真有仓库外文件被
     漏掉，被丢下的候选可能全在仓库内）。置位条件：
     - 候选超出第 1 条的上限（丢掉的是最早编辑的）——未判断完；
     - connector 回 `classifyIncomplete`（它自己的数量/总量/别名上限、超长或含
       NUL 的路径、时间预算、git 没能回答）——未判断完；
     - 并入文件与 git 文件共享 500 文件和 2 MiB 原始 patch 预算（按 UTF-8 字节
       计，与 connector 的 `maxBytes` 同一单位）——已知漏文件。装入按各文件
       **最后一次编辑从新到旧**进行，放不下的跳过、继续尝试更早编辑的（可能更小
       的）文件，装完再按原来的显示顺序排列；所以页面放不下时丢的是最早编辑的
       文件，而不是用户刚看到变化的那个；
     - 保证不会让本来没超 14 MiB 序列化上限的页面因并入而 502：git 页面单独
       放得下、加上并入项放不下时，从最早编辑的并入项开始丢弃——已知漏文件；
       标志本身也放不下时不加；
     - git 页面本身已截断（已到上限）时不并入任何文件，只置这个标志，免得并入项
       出现在「仅显示前面这些文件」的页尾之后、语义混乱——已知漏文件（若有
       可并入的文件）。
   - `outsideWindowed: true`——本会话的 `file_change` 行超过 501 行（窗口截断），
     更早、只在窗口外编辑过的仓库外文件 server 不知道；窗口内的仓库外文件照常
     并入，但不做累计重建、只走拼接（窗口外可能还有更早的编辑，从中途开始重建
     会出错）。这不等于确有文件缺失：窗口外的行完全可能只改了仓库内文件或已在
     窗口内的文件。要准确判断需要读出窗口外所有行的 payload（含完整 diff），
     代价与本页面现有的读取同量级甚至更大，所以不做；改为与
     `outsideIncomplete` 分开，客户端可以给出更弱的提示或不提示。两个都适用时
     两个都带。
   累计重建自己的 `truncated`（10 秒期限或字节上限）不再传染：没重建的文件
   已由拼接补齐，只有最终确实没放进页面的文件才算不完整。
   iOS 第二部分文案建议：`outsideIncomplete` →「部分仓库外的改动可能未列出」
   （用「可能」：它不保证确有文件缺失，不要写成「有文件未列出」）；
   `outsideWindowed`（且没有 `outsideIncomplete`）→ 不打扰，或在列表末尾用
   次要文字「更早的仓库外改动可能未列出」；不要让长会话常驻一条警告。
6. 时间预算。iOS `APIClient` 的 `timeoutIntervalForRequest` 是 30 秒，而这个
   接口在页面算完之前不发任何字节。server 从收到请求开始计 25 秒预算：
   - connector 的分类在 `git.diff` 内、diff 算完之后进行，只用
     `classifyBudgetSeconds` 剩下的部分（最多 5 秒，见第 2 条），给后面的并入
     留出 1 秒；
   - `git.diff` 之后的累计重建只用剩余时间（最多原来的 20 秒），剩余不足 1 秒
     时不发，直接拼接（开关打开时，非 Git 会话的累计重建同样受这个预算约束）；
   - `git.diff` 本身的 60 秒超时**不变**：它是仓库页面本身（与 M4b 无关的旧
     行为），缩短它会让慢仓库直接报错而不是晚一点显示。所以一次很慢的 diff
     仍可能让整页超过 30 秒，这是改前就有的已知项；M4b 新增的工作（分类、
     重建）都不会再往上加时间。
7. 兜底：并入过程中任何异常都记日志并返回只含仓库的页面（与旧行为相同）。

不并入：`pushedCommits`（带 `head`）和 `scope=commit`——它们是提交视图，server
不发 `classifyPaths`。降级：旧 connector 不认识 `classifyPaths`、不回
`outsidePaths` 时页面与以前逐字节相同（不加任何标志）；新 connector 配旧 server
时没有 `classifyPaths`，connector 什么也不多回；connector 离线时与现状一样报错
（不新增失败点）；累计重建失败只退到拼接。
`outsidePaths`/`outsideAliases`/`outsideIgnored`/`classifyIncomplete` 在任何分支
（非 Git、提交视图、无候选）都不下发给客户端：server 拿到 `git.diff` 结果后先
把它们取走。旧 iOS 客户端的 `V2FileDiff`/`V2SessionChanges` 是合成的
`Decodable`，未知字段（`source`、`outsideRepo`、`ignored`、`outsideIncomplete`、
`outsideWindowed`）被忽略，`files` 结构不变，按路径作 id；它会把这些文件当普通
文件显示（绝对路径），也看不到两个标志。区分「仓库外」「被忽略」标识和「可能
不完整」的文案需要 iOS 改动（放在第二部分或后续 UI 改动里）；`sourceNote`
「显示本分支的提交和尚未提交的编辑」对并入部分也不准确（并入部分的基准是整个
会话，或 501 行窗口），同样留给 iOS。

开关：`AGENT_SERVER_CHANGES_OUTSIDE_REPO=0`（或 `false`/`no`/`off`）关闭整个
M4b 第一部分，此时 Git 页和非 Git 页都与改前一致：不发 `classifyPaths` /
`classifyBudgetSeconds`；`changes[]` 为空、只有 `content.path` 的行在非 Git 页
和累计重建链里都不读（改前就不读）；非 Git 页的累计重建用原来的 20 秒，不受
25 秒请求预算约束；`paths` 不加单条 4096 字符、总计 256 KiB 的上限。这三项
都是随并入一起做的改进，所以跟着开关走，而不是作为独立修复常开。测试
`test_flag_off_*` 逐项断言；另外用改前（HEAD）的 `sessions_changes.py` 与改后
版本在开关关闭时跑过 648 种组合（非 Git/Git、单文件形状、超长路径、窗口截断、
累计重建成功/失败、提交视图等），请求参数、超时和响应逐字节相同。

仍会出现「胶囊有数、页面没有/不一致」的情况（已知、不在本部分修）：仓库内
改了又改回去的文件（净变化为零，git 无差异，显示它反而错）；集成分支上已
提交的编辑（`base=HEAD` 是该视图的定义，第二部分的「本轮回合」scope 解决）；
只做过 Write 覆盖的仓库外文件（没有改前内容，无法给出 diff）；符号链接环等
无法解析的路径；`content.path` 与 `changes[]` 指向不同文件的行（第 1 条）；
旧 connector 或开关关闭；页面已满或窗口截断时（现在有 `outsideIncomplete` /
`outsideWindowed` 标出）；以及下面几项：

- **删除仓库里原本存在的被忽略文件**（如会话删掉了 `.env`）：候选在仓库内、
  已不存在、git 不列，按第 2 条留在仓库一侧，而 git 页显示不了被忽略的文件，
  于是胶囊有删除计数、页面没有。改前同样不显示（不是回归）。要修需要对这类
  候选再跑一次只读的 `git check-ignore`（不带 `--no-index`，已跟踪的不报），
  命中的按删除并入，并处理被删除的被忽略目录等新边界；这是新的 git 调用和新
  语义，不在本部分做。
- **N7 只覆盖仓库根以下**（推断，未在 macOS 上实测）：候选在**仓库根这一段**
  的大小写与 `git rev-parse --show-toplevel` 不同时（`~/Projects/MyApp/.env`
  对 `/Users/u/projects/myapp`），算不出相对路径，被忽略的文件不并入（维持
  旧行为，不会重复）。另外大小写不敏感是按平台（macOS/Windows）判断而不是按卷：
  macOS 上**区分大小写**的 APFS 卷里，若已跟踪的 `Readme.md` 与另一个被忽略的
  `README.md` 同时是候选，后者按 casefold 会被当成「git 列出了」，它的编辑不
  显示。条件很窄，不做逐卷探测。
- **connector→server 帧**：分类相关的键已有上限（各约 256 Ki 字符，见第 2 条），
  合计约 1 MiB；server 的 14 MiB 检查针对下发给客户端的页面，与 uvicorn 默认
  16 MiB 入站上限之间留有约 2 MiB。若分类键用满且 git 页本身序列化后接近
  14 MiB，加上 JSON 对非 ASCII 字符的转义，理论上仍可能越过 16 MiB 使这次 RPC
  失败；现实中几乎不可能出现，不再进一步收紧。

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
为 cumulative/turn）不显示菜单。M4b 第一部分（仓库外文件并入）已完成，见
「仓库外的文件」；第二部分（菜单里的「本轮回合」scope）尚未做。iOS 在某个
scope 读取失败时仍保留标题菜单，失败页另有“回到全部变更”；scopes 首次读取失败时，失败页的重试会重新拉菜单。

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
