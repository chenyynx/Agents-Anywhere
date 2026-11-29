# Wiki（M1，实施中）

Wiki 是一个由 connector 主机拥有的 markdown 文件夹。文件是唯一真源；
手机端只做浏览、编辑和本地显示，不产生第二份正本。

本期没有独立的 `/wiki` 资源：iOS 直接使用 connector 的 workspace 文件接口，
并新增了三个文件操作。实时 watcher、服务端库注册表和 MCP 在后续里程碑。

## 复用的接口

| 接口 | 用途 |
| --- | --- |
| `POST /connectors/{id}/fs/list?root=` | 浏览目录（远端目录选择器） |
| `POST /connectors/{id}/fs/readText?root=` | 读取笔记正文，返回 `sha256` |
| `POST /connectors/{id}/fs/write?root=` | 写入正文；`ifMatch` 做乐观并发 |

`fs/write` 的 `ifMatch`：

- 64 位 sha256：文件必须仍等于该 hash，否则返回 `stale`；
- 空字符串：**仅创建**，文件已存在时返回 `stale`；
- `null`：无条件写入（只用于非笔记场景）。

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

重命名/移动文件；目标已存在时失败，不覆盖。

```json
{ "path": "A.md", "destination": "笔记/A.md" }
```

### `POST /connectors/{id}/fs/trash?root=`

把文件移入库内 `.trash/`，不物理删除。

```json
{ "path": "笔记/A.md" }
```

返回 `{ "path": "<trash path>", "previousPath": "<source>" }`。

## iOS 侧

- 库注册表在手机本地（`aa.wiki.vaults.v1`），记录 connector、绝对路径、
  模板和创建时间；服务端注册表在后续里程碑加入。
- 笔记列表来自 `fs/walk`；正文按需 `fs/readText`；保存带上次读取的 `sha256`。
- 模板由 connector 在创建时确定性写入：目录 + 使用说明 + AGENTS.md +
  笔记模板；写入失败不会覆盖已有文件。
