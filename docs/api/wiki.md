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
  "skipHidden": true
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
