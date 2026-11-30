# Wiki M1.5 — 接口冻结（2026-12-01）

> 分支：`feat/wiki-m15-editor`（从 `feat/wiki` `af35972` 起）。
> 目标：原生 Markdown 编辑器 + 工具栏 + `[[` 补全 + 附件 + 保存/冲突。
> 本文只冻结跨模块签名和文件所有权；实现细节由各代理决定，但签名不得擅自改。

## 0. 编译边界（很重要）

- `ios/Package.swift` 的 `ClientCore` 包含 `Models/`、`Repositories/`、`Business/`、`API/`、`Network/`、`Domain/`，**排除 `Views/`**；它同时在 macOS 15 上编译（`swift test`）。
- **`Models/` / `Repositories/` 里不能 import UIKit**，否则 macOS 测试编译失败。
- `Views/` 只在 app target 编译，可以 import SwiftUI/UIKit/Textual。
- 本机没有 Swift 工具链；质量门禁是 GitHub Actions 的 `test`（ClientCore）+ `build`（app target）。

## 1. 共享类型（已落地）

`Models/Wiki/WikiEditingModels.swift`：

- `WikiSaveOutcome`：`.saved(WikiNote)` / `.stale(device: WikiNote?)` / `.failed(String)`
- `WikiEditError.stale`
- `WikiEditConflict`：`path` / `mine` / `device: WikiNote?`
- `WikiEditorCommand`：heading/bold/italic/bulletList/numberedList/quote/inlineCode/codeBlock/link/attachment/dismissKeyboard
- `WikiEditorMode`：source / livePreview

## 2. WikiModel（C 负责，改 `Models/Wiki/WikiModel.swift`）

```swift
func saveOutcome(path: String, content: String, baseHash: String?) async -> WikiSaveOutcome
func deviceNote(path: String) async -> WikiNote?
func saveOverDevice(path: String, content: String, baseHash: String) async -> WikiSaveOutcome
func uploadForEditor(_ file: WikiUploadFile, folder: String) async -> String?
func resolveAttachment(_ target: String) -> WikiAttachmentSummary?
```

约定：

- `saveOutcome`：成功时 `await refresh()` + `writeThroughCachedContent`；stale 时尽量 `deviceNote` 填入；其他错误 `.failed(WikiFileErrorMapping.message(for:))`。
- `deviceNote`：network-first，失败返回 nil 并设置 `errorMessage`；不要回退 mirror（冲突判断要设备版本）。
- `saveOverDevice`：用调用方传入的 `baseHash`（冲突 sheet 上那份设备副本的 sha）写，**不要先重读最新 sha**；重读会静默覆盖 sheet 打开后设备上的新改动。仍然 stale 就把新的 device 带回去。
- `uploadForEditor`：先幂等 `makeDirectory(folder)`，再 `client.upload`；返回最终 vault 相对路径；失败返回 nil 并设置 `errorMessage`。文件名冲突自动 `名字 2.ext`。
- `resolveAttachment`：路径优先，唯一文件名兜底；不返回目录。
- 原 `save(path:content:baseHash:)` 可以删除或改成调用 `saveOutcome` 的 wrapper；当前唯一调用方是 `WikiNoteScreen`。

## 3. WikiClient / 错误分类（C 负责）

`Repositories/Wiki/WikiClient.swift`：

```swift
func save(...) async throws -> WikiNote   // 签名不变；stale 抛 WikiEditError.stale
```

`Models/Wiki/WikiFiles.swift`：

```swift
static func WikiFileErrorMapping.isStale(_ error: Error) -> Bool
```

判定顺序：

1. `HTTPError.server(412, _, _)`
2. `HTTPError.server(_, _, detail)` 的 `detail["code"] == "stale"`
3. `V2RuntimeError.code == "stale"` / `V2ClientFailure.code == "stale"`
4. 旧 server 502 文案：`file changed on disk` / `file already exists (create-only write)` / `file disappeared (expected sha256=`

## 4. 纯编辑核心（B 负责，新文件 `Models/Wiki/WikiMarkdownEditing.swift`）

```swift
nonisolated enum WikiMarkdownEditing {
    struct Replacement: Equatable, Sendable {
        let text: String
        let selection: NSRange
    }

    static func wrap(_ text: String, selection: NSRange, marker: String) -> Replacement
    static func toggleHeading(_ text: String, selection: NSRange, level: Int) -> Replacement
    static func toggleBulletList(_ text: String, selection: NSRange) -> Replacement
    static func toggleNumberedList(_ text: String, selection: NSRange) -> Replacement
    static func toggleQuote(_ text: String, selection: NSRange) -> Replacement
    static func insertCodeBlock(_ text: String, selection: NSRange) -> Replacement
    /// nil 表示让 UITextView 自己插入换行。
    static func newlineReplacement(_ text: String, selection: NSRange) -> Replacement?

    struct LinkContext: Equatable, Sendable {
        let range: NSRange   // 从 "[[" 到光标
        let query: String
    }
    static func linkContext(in text: String, cursor: Int) -> LinkContext?
    static func applyLink(
        _ text: String,
        context: LinkContext,
        target: String,
        alias: String?
    ) -> Replacement

    static func imageMarkdown(path: String, alt: String) -> String
    static func fileLinkMarkdown(path: String, name: String) -> String
}
```

约定：

- 全部用 `NSString`/NSRange（UTF-16），覆盖中文、emoji。
- `newlineReplacement` 只处理 `- ` / `1. ` / `> ` 续写与空项退出；其他情况返回 nil。
- `linkContext` 排除 fenced code 和行内代码；遇到 `]]`、`|`、`#` 后不再补全。
- `applyLink` 要处理光标后已有 `]]` 的情况，不能写出 `]]]]`。

## 5. 解析与阅读态（D 负责）

`Models/Wiki/WikiModels.swift`：

```swift
static func rewriteMarkdown(_ text: String, notePath: String? = nil) -> String
static func imageURL(path: String, name: String?) -> URL?
static func imagePath(from url: URL) -> String?
```

- 兼容现有 `rewriteMarkdown(_:)` 调用（默认参数）。
- `![[附件/x.jpg]]` 重写成 `![alt](aa-wiki-image://open?path=...&name=...)`；`[[附件/x.pdf|名]]` 仍是普通链接。
- 标准相对图片 `![](附件/x.jpg)` 由 loader 按 notePath 解析。

`Views/Wiki/WikiInlineImage.swift`（app target）：

```swift
nonisolated struct WikiInlineImageLoader: AttachmentLoader { var noteFolder: String = "" }
nonisolated struct WikiInlineImageAttachment: Attachment
struct WikiInlineImageView: View   // @Environment(WikiModel.self)
```

`Views/Wiki/WikiAttachmentPicker.swift`（app target）：

```swift
struct WikiAttachmentPicker: View {
    let model: WikiModel
    let folder: String
    var onInsert: (String) -> Void   // 返回要插入的 Markdown
}
```

## 6. 编辑 UI（E 负责，全部新文件）

```swift
struct WikiMarkdownEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var selection: NSRange
    var isEditable: Bool
    var isFocused: Bool
    var onFocusChange: (Bool) -> Void
    var onNewline: ((String, NSRange) -> WikiMarkdownEditing.Replacement?)?
}

struct WikiEditorToolbar: View {
    var onCommand: (WikiEditorCommand) -> Void
}

struct WikiLinkCompletionPanel: View {
    let query: String
    let notes: [WikiNoteSummary]
    let isCreating: Bool
    let errorText: String?
    var onPick: (WikiNoteSummary) -> Void
    var onCreate: () -> Void
    var onClose: () -> Void
}
```

约定：

- 不碰 `WikiNoteScreen.swift`、`WikiStyle.swift`、`Localizable.xcstrings`。
- `WikiMarkdownEditor` 用 `UITextView(usingTextLayoutManager: true)`；marked text 期间不回写、不重置选区。
- 工具栏视觉用 `WikiStyle` 现有 token；如果缺 token，先在代理报告里列出，不要自己改 `WikiStyle.swift`。

## 7. 冲突 sheet（F 负责，新文件）

```swift
struct WikiConflictSheet: View {
    let conflict: WikiEditConflict
    let isResolving: Bool
    let errorText: String?
    var onKeepMine: () -> Void
    var onUseDevice: () -> Void
    var onSaveCopy: () -> Void
    var onCancel: () -> Void
}
```

- 设备文件消失（`conflict.device == nil`）时只显示「另存副本 / 放弃」。
- 不碰 `WikiNoteScreen.swift`。

## 8. 主会话（我）

- `Views/Wiki/WikiNoteScreen.swift` 总装
- `Views/Wiki/WikiStyle.swift`（如需要）
- `Resources/Localization/Localizable.xcstrings`
- 最终 diff 审查、`aa-ios-check`、CI

## 9. 文件所有权（不得越界）

| 代理 | 只允许改 |
|---|---|
| A | `server/agent_server/services/connector_rpc.py`、`services/workspace.py`、`api/error_handlers.py`、`api/connector_common.py`、`server/tests/test_backend_mvp.py`、`docs/api/wiki.md` |
| B | `Models/Wiki/WikiMarkdownEditing.swift`、`Tests/ClientCoreTests/WikiMarkdownEditingTests.swift` |
| C | `Models/Wiki/WikiModel.swift`、`Repositories/Wiki/WikiClient.swift`、`Models/Wiki/WikiFiles.swift`、`Tests/ClientCoreTests/WikiFileTests.swift`、`Tests/ClientCoreTests/WikiModelTests.swift` |
| D | `Models/Wiki/WikiModels.swift`、`Views/Wiki/WikiInlineImage.swift`、`Views/Wiki/WikiAttachmentPicker.swift`、`Tests/ClientCoreTests/WikiTests.swift` |
| E | `Views/Wiki/WikiMarkdownEditor.swift`、`Views/Wiki/WikiEditorToolbar.swift`、`Views/Wiki/WikiLinkCompletionPanel.swift` |
| F | `Views/Wiki/WikiConflictSheet.swift` |
| 我 | 其余文件（尤其 `WikiNoteScreen.swift`、`WikiStyle.swift`、`Localizable.xcstrings`） |

如需要越界，停下来报告，不要改别人的文件。
