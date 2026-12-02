#if canImport(UIKit)
import Textual
import UIKit

/// TextKit 2 measurement for the assistant body. The same attributed strings
/// are handed to the block text views, so measurement and rendering are one
/// engine (the shape the Claude app uses: `NSTextLayoutManager` with a
/// detached `NSTextContainer`).
@MainActor
enum AssistantMarkdownTextLayout {
    /// Textual's CSS-style margin collapsing: the gap between two blocks is
    /// the larger of the previous block's bottom margin and the next block's
    /// top margin. The values come from AA's existing typography scheme, not
    /// from a redesign.
    struct BlockMargins {
        let top: CGFloat?
        let bottom: CGFloat?
    }

    static func margins(for block: AssistantMarkdownBlock) -> BlockMargins {
        // Textual's `.fontScaled` multiplies the reference ratio by the current
        // body size; keep the same conversion here.
        let scale = ChatMetrics.bodySize / ChatMetrics.referenceBodySize
        func scaled(_ points: CGFloat) -> CGFloat { points * scale }
        switch block {
        case .text(let text):
            return BlockMargins(
                top: scaled(ChatMetrics.paragraphSpacing),
                bottom: text.headingLevel == nil ? nil : scaled(8))
        case .code, .table:
            return BlockMargins(
                top: scaled(ChatMetrics.codeBlockMargin),
                bottom: scaled(ChatMetrics.codeBlockMargin))
        case .list, .quote, .image, .math:
            // The legacy renderer treats an image or a display formula as a
            // paragraph block, so it takes the paragraph's top margin.
            return BlockMargins(top: scaled(ChatMetrics.paragraphSpacing), bottom: nil)
        case .divider:
            // Textual's themed break spacing is `.fontScaled(top: 1.6,
            // bottom: 1.6)`; both sides carry it so the collapsed margin with
            // a neighbouring paragraph is the same 1.6em.
            let spacing = 1.6 * ChatMetrics.bodySize
            return BlockMargins(top: spacing, bottom: spacing)
        }
    }

    static func spacing(after block: AssistantMarkdownBlock,
                        before next: AssistantMarkdownBlock) -> CGFloat {
        max(margins(for: block).bottom ?? 0,
            margins(for: next).top ?? 0)
    }

    /// Height of one text block, wrapped to `width`. Pixel-rounded the same way
    /// `MarkdownBlockSizing` rounds a Textual block.
    static func height(of attributed: NSAttributedString,
                       width: CGFloat,
                       displayScale: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite, attributed.length > 0 else { return 0 }
        // b1909 probe: every long scroll gap ran through here (list rows
        // measure their blocks in `stackHeight`, then `make` measures the same
        // strings again; each call builds a fresh TextKit stack and ICU break
        // iterator). Memoise by string identity; length + text hash guard a
        // mutable instance that was edited in place.
        // A UITextView's live text storage keeps its identity, length and text
        // while a Dynamic Type change swaps its fonts; never memoise it.
        if attributed is NSTextStorage {
            return measureHeight(of: attributed, width: width, displayScale: displayScale)
        }
        let box = TextHeightMemo.box(for: attributed)
        let memoKey = TextHeightMemo.Key(width: width, displayScale: displayScale)
        if let hit = box.heights[memoKey] { return hit }
        let measured = measureHeight(of: attributed, width: width, displayScale: displayScale)
        box.heights[memoKey] = measured
        return measured
    }

    private static func measureHeight(of attributed: NSAttributedString,
                                      width: CGFloat,
                                      displayScale: CGFloat) -> CGFloat {
        let storage = NSTextContentStorage()
        storage.attributedString = attributed
        let manager = NSTextLayoutManager()
        storage.addTextLayoutManager(manager)
        let container = NSTextContainer(
            size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        manager.ensureLayout(for: manager.documentRange)
        let used = manager.usageBoundsForTextContainer.maxY
        guard used.isFinite, used > 0 else { return 0 }
        return roundUp(used, scale: displayScale)
    }

    /// TextKit's used size at the given wrap width. The user bubble hugs the
    /// longest *wrapped* line; the unbounded `intrinsicSize` below instead
    /// hands any text wider than the column the whole column, which left a
    /// two-line URL with half a bubble of empty trailing space (pp
    /// 2026-11-08).
    static func wrappedSize(of attributed: NSAttributedString,
                            width: CGFloat,
                            displayScale: CGFloat) -> CGSize {
        guard width > 0, width.isFinite, attributed.length > 0 else { return .zero }
        let storage = NSTextContentStorage()
        storage.attributedString = attributed
        let manager = NSTextLayoutManager()
        storage.addTextLayoutManager(manager)
        let container = NSTextContainer(
            size: CGSize(width: width, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        manager.ensureLayout(for: manager.documentRange)
        let used = manager.usageBoundsForTextContainer
        guard used.width.isFinite, used.width > 0,
              used.maxY.isFinite, used.maxY > 0 else { return .zero }
        return CGSize(width: min(width, roundUp(used.width, scale: displayScale)),
                      height: roundUp(used.maxY, scale: displayScale))
    }

    /// TextKit's used size for an attributed string laid out without wrapping.
    /// Code blocks scroll horizontally, so their intrinsic width is what sets
    /// the scroll content and their height must not depend on the column.
    static func intrinsicSize(of attributed: NSAttributedString,
                              displayScale: CGFloat) -> CGSize {
        guard attributed.length > 0 else { return .zero }
        let storage = NSTextContentStorage()
        storage.attributedString = attributed
        let manager = NSTextLayoutManager()
        storage.addTextLayoutManager(manager)
        let container = NSTextContainer(
            size: CGSize(width: 1_000_000, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.textContainer = container
        manager.ensureLayout(for: manager.documentRange)
        let used = manager.usageBoundsForTextContainer
        guard used.width.isFinite, used.height.isFinite, used.height > 0 else { return .zero }
        return CGSize(width: roundUp(used.width, scale: displayScale),
                      height: roundUp(used.height, scale: displayScale))
    }

    /// Code text size, memoised by the same key + digest the height cache
    /// uses. The height computation and the card's own init both need the
    /// unbounded layout of the source; without this they laid the whole code
    /// block out twice, and a long card was the single most expensive block on
    /// the device probe (max 60 ms).
    private struct IntrinsicKey: Hashable {
        let key: String
        let digest: Int
        let displayScale: CGFloat
        let typographyRevision: Int
    }

    private static var intrinsicSizes: [IntrinsicKey: CGSize] = [:]
    private static var intrinsicOrder: [IntrinsicKey] = []
    private static let intrinsicLimit = 256

    static func cachedIntrinsicSize(of attributed: NSAttributedString,
                                    displayScale: CGFloat,
                                    key: String?,
                                    digest: Int,
                                    typographyRevision: Int) -> CGSize {
        guard let key else {
            return intrinsicSize(of: attributed, displayScale: displayScale)
        }
        let scale = displayScale > 0 && displayScale.isFinite ? displayScale : 1
        let cacheKey = IntrinsicKey(
            key: key, digest: digest,
            displayScale: (scale * 100).rounded() / 100,
            typographyRevision: typographyRevision)
        if let hit = intrinsicSizes[cacheKey] { return hit }
        let size = intrinsicSize(of: attributed, displayScale: displayScale)
        intrinsicSizes[cacheKey] = size
        intrinsicOrder.append(cacheKey)
        if intrinsicOrder.count > intrinsicLimit {
            let drop = intrinsicOrder.count - intrinsicLimit
            for old in intrinsicOrder.prefix(drop) { intrinsicSizes[old] = nil }
            intrinsicOrder.removeFirst(drop)
        }
        return size
    }

    /// Rounded height of a table block. The grid is fixed at parse time, so no
    /// width is needed; this mirrors the `.table` case below and gives the
    /// incremental table path the same value the layout stored.
    static func tableHeight(of table: AssistantTableBlock,
                            displayScale: CGFloat) -> CGFloat {
        roundUp(table.totalHeight, scale: displayScale)
    }

    /// Height of any block, from the same measurements its view installs as
    /// explicit constraints.
    static func height(of block: AssistantMarkdownBlock,
                       width: CGFloat,
                       displayScale: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite else { return 0 }
        switch block {
        case .text(let text):
            return height(of: text.attributed, width: width, displayScale: displayScale)
        case .list(let list):
            var total: CGFloat = 0
            for (index, item) in list.items.enumerated() {
                if index > 0 { total += list.itemSpacing }
                let contentWidth = max(0, width - list.contentIndent(for: item.marker))
                total += stackHeight(of: item.blocks,
                                     width: contentWidth,
                                     uniformSpacing: list.itemSpacing,
                                     displayScale: displayScale)
            }
            return roundUp(total, scale: displayScale)
        case .quote(let quote):
            let contentWidth = max(0, width - quote.inset)
            let total = stackHeight(of: quote.blocks,
                                    width: contentWidth,
                                    displayScale: displayScale)
            return roundUp(total, scale: displayScale)
        case .code(let code):
            let divider = displayScale > 0 && displayScale.isFinite
                ? 1 / displayScale : 1
            let textHeight = intrinsicSize(of: code.code,
                                           displayScale: displayScale).height
            return roundUp(code.headerHeight + divider
                           + code.contentPadding * 2 + textHeight,
                           scale: displayScale)
        case .table(let table):
            // Column widths are capped and fixed at parse time, so the grid
            // scrolls sideways instead of reflowing against the row width.
            return roundUp(table.totalHeight, scale: displayScale)
        case .image(let image):
            // The reserved box is the legacy attachment's footprint; the
            // loaded image only ever draws inside it.
            return roundUp(image.reservedSize(columnWidth: width).height,
                           scale: displayScale)
        case .math(let math):
            return roundUp(math.metrics(columnWidth: width).size.height,
                           scale: displayScale)
        case .divider:
            // `Divider().frame(minHeight: 1)`.
            return roundUp(1, scale: displayScale)
        }
    }

    /// Column widths and row heights for a table, from the same TextKit engine
    /// the cell text views use. The table's own width is the sum of the columns
    /// and does not depend on the timeline column.
    static func tableMetrics(rows: [[NSAttributedString]],
                             paddingHorizontal: CGFloat,
                             paddingVertical: CGFloat) -> (widths: [CGFloat], heights: [CGFloat]) {
        let columnCount = max(1, rows.map { $0.count }.max() ?? 0)
        var widths = Array(repeating: paddingHorizontal * 2, count: columnCount)
        // Metrics are baked into the document, before a cell knows the
        // display scale; rounding to whole points keeps the two consumers
        // identical and costs at most one point against the product.
        let metricScale: CGFloat = 1
        for row in rows {
            for (column, cell) in row.enumerated() where column < columnCount {
                let ideal = intrinsicSize(of: cell, displayScale: metricScale).width
                widths[column] = min(
                    max(widths[column], ideal + paddingHorizontal * 2),
                    ChatMetrics.tableContentWidthCap)
            }
        }
        let heights = rows.map { row -> CGFloat in
            var tallest: CGFloat = 0
            for (column, cell) in row.enumerated() where column < columnCount {
                let textWidth = max(0, widths[column] - paddingHorizontal * 2)
                tallest = max(tallest,
                    height(of: cell, width: textWidth, displayScale: metricScale)
                        + paddingVertical * 2)
            }
            return tallest
        }
        return (widths, heights)
    }

    /// Height of a vertical block stack. Individual blocks are already
    /// pixel-rounded; the caller decides whether the sum needs its own round.
    static func stackHeight(of blocks: [AssistantMarkdownBlock],
                            width: CGFloat,
                            uniformSpacing: CGFloat? = nil,
                            displayScale: CGFloat) -> CGFloat {
        var total: CGFloat = 0
        for (index, block) in blocks.enumerated() {
            if index > 0 {
                total += uniformSpacing
                    ?? spacing(after: blocks[index - 1], before: block)
            }
            total += height(of: block, width: width, displayScale: displayScale)
        }
        return total
    }

    /// The legacy renderer places each `MarkdownBlockSnapshot` in a VStack with
    /// this spacing; blocks inside one snapshot use Textual's collapsed
    /// margins instead.
    static let snapshotSpacing: CGFloat = 12

    static func topLevelSpacing(after index: Int,
                                in document: AssistantMarkdownDocument) -> CGFloat {
        guard document.blocks.indices.contains(index + 1),
              document.blockGroups.indices.contains(index),
              document.blockGroups.indices.contains(index + 1) else { return 0 }
        // [E] The Code page's official Markdown renderer uses one block gap
        // (`blockSpacing = 16`, 0x10170a9c8). AA's Chat path keeps its
        // snapshot boundary and collapsed margins.
        if let blockSpacing = document.blockSpacing {
            if let roles = document.codeRoles,
               let headingGap = headingGap(
                    after: document.blocks[index],
                    before: document.blocks[index + 1],
                    roles: roles) {
                return headingGap
            }
            return blockSpacing
        }
        if document.blockGroups[index] != document.blockGroups[index + 1] {
            return snapshotSpacing
        }
        return spacing(after: document.blocks[index],
                       before: document.blocks[index + 1])
    }

    /// Heading spacing for the Code page, expressed as the gap between two
    /// top-level blocks so the renderer's stack and this measurement share one
    /// number (a paragraph-style `paragraphSpacingBefore/After` inside a
    /// single-block text view would be outside the stack's control).
    ///
    /// Evidence: `EVIDENCE/round19/typography-inline.md` §1.2 — before =
    /// size × 0.4 (9.6 / 8.0 / 6.8), after = size × 0.6 (14.4 / 12.0 / 10.2).
    /// TextKit's paragraph spacing applies the previous paragraph's after and
    /// the next paragraph's before, so a heading adjacent to another heading
    /// adds both.
    private static func headingGap(after block: AssistantMarkdownBlock,
                                   before next: AssistantMarkdownBlock,
                                   roles: CodePageMarkdownRoles) -> CGFloat? {
        let bottom = headingLevel(of: block).map {
            roles.headingSize(for: $0) * roles.headingBottomSpacingMultiplier
        }
        let top = headingLevel(of: next).map {
            roles.headingSize(for: $0) * roles.headingTopSpacingMultiplier
        }
        guard bottom != nil || top != nil else { return nil }
        return (bottom ?? 0) + (top ?? 0)
    }

    private static func headingLevel(of block: AssistantMarkdownBlock) -> Int? {
        guard case .text(let text) = block else { return nil }
        return text.headingLevel
    }

    /// Sum of the block heights plus the same spacing the cell stack uses.
    static func measure(_ document: AssistantMarkdownDocument,
                        width: CGFloat,
                        displayScale: CGFloat) -> CGFloat {
        measure(document, width: width, displayScale: displayScale,
                cache: nil, typographyRevision: 0)
    }

    /// The same sum with per-block memoisation. A streaming tick reparses only
    /// the open tail, so every settled block keeps its key and digest and hits
    /// the cache; only the tail block runs TextKit again.
    static func measure(_ document: AssistantMarkdownDocument,
                        width: CGFloat,
                        displayScale: CGFloat,
                        cache: AssistantMarkdownBlockHeightCache?,
                        typographyRevision: Int = 0) -> CGFloat {
        let keyed = document.blockKeys.count == document.blocks.count
            && document.blockDigests.count == document.blocks.count
        var total: CGFloat = 0
        for (index, block) in document.blocks.enumerated() {
            if index > 0 { total += topLevelSpacing(after: index - 1, in: document) }
            if keyed {
                total += height(of: block, width: width, displayScale: displayScale,
                                key: document.blockKeys[index],
                                digest: document.blockDigests[index],
                                typographyRevision: typographyRevision,
                                cache: cache)
            } else {
                total += height(of: block, width: width, displayScale: displayScale)
            }
        }
        return total
    }

    /// Height of one keyed block, memoised when a cache is supplied. The key
    /// carries the content digest, width bucket, display scale and typography
    /// revision, so no caller can inherit a height from a different layout.
    static func height(of block: AssistantMarkdownBlock,
                       width: CGFloat,
                       displayScale: CGFloat,
                       key: String?,
                       digest: Int,
                       typographyRevision: Int,
                       cache: AssistantMarkdownBlockHeightCache?) -> CGFloat {
        guard let key, let cache else {
            return height(of: block, width: width, displayScale: displayScale)
        }
        if case .code(let code) = block {
            // The intrinsic size is the whole cost of a code block's height;
            // the arithmetic around it is free, and the card's init reads the
            // same entry instead of laying the source out again.
            let textSize = cachedIntrinsicSize(
                of: code.code, displayScale: displayScale, key: key,
                digest: digest, typographyRevision: typographyRevision)
            let divider = displayScale > 0 && displayScale.isFinite
                ? 1 / displayScale : 1
            return roundUp(code.headerHeight + divider
                           + code.contentPadding * 2 + textSize.height,
                           scale: displayScale)
        }
        return cache.height(
            blockKey: key, digest: digest, width: width,
            displayScale: displayScale,
            typographyRevision: typographyRevision
        ) {
            height(of: block, width: width, displayScale: displayScale)
        }
    }

    private static func roundUp(_ value: CGFloat, scale: CGFloat) -> CGFloat {
        guard value.isFinite, value > 0 else { return 0 }
        let s = scale > 0 && scale.isFinite ? scale : 1
        return ceil(value * s) / s
    }
}

/// Identity memo for `AssistantMarkdownTextLayout.height(of:width:displayScale:)`.
/// Keys are the attributed string objects themselves (pointer identity, weak),
/// so a parsed block's strings measure once per width for as long as the block
/// lives. A string mutated in place (same object, new text) fails the
/// length/hash check and starts a fresh box.
@MainActor
enum TextHeightMemo {
    struct Key: Hashable {
        let width: CGFloat
        let displayScale: CGFloat
    }

    final class Box {
        let length: Int
        let textHash: Int
        var heights: [Key: CGFloat] = [:]
        init(length: Int, textHash: Int) {
            self.length = length
            self.textHash = textHash
        }
    }

    private static let table = NSMapTable<NSAttributedString, Box>(
        keyOptions: [.weakMemory, .objectPointerPersonality],
        valueOptions: [.strongMemory])

    static func box(for attributed: NSAttributedString) -> Box {
        let length = attributed.length
        let textHash = (attributed.string as NSString).hash
        if let box = table.object(forKey: attributed),
           box.length == length, box.textHash == textHash {
            return box
        }
        let box = Box(length: length, textHash: textHash)
        table.setObject(box, forKey: attributed)
        return box
    }
}

/// Per-block height memo for the streaming text path. The official leaf caches
/// its block heights by block identity; this cache is keyed by the same
/// identity plus every input that can change a height, so a hit is only
/// possible when the answer would be identical.
///
/// Eviction is FIFO at a fixed ceiling: a long reply has a few hundred blocks
/// at most, and the cache is already reset by the leaf when typography or the
/// document generation changes.
@MainActor
final class AssistantMarkdownBlockHeightCache {
    /// One cache for the measurer and the leaf. False hits are impossible
    /// because the key carries the content digest; duplicate entries for two
    /// replies are only wasted slots, not wrong heights.
    static let shared = AssistantMarkdownBlockHeightCache()

    private struct Key: Hashable {
        let block: String
        let digest: Int
        let width: CGFloat
        let displayScale: CGFloat
        let typographyRevision: Int
    }

    private var storage: [Key: CGFloat] = [:]
    private var order: [Key] = []
    private let limit: Int

    init(limit: Int = 512) {
        self.limit = max(1, limit)
    }

    var count: Int { storage.count }

    func height(blockKey: String, digest: Int, width: CGFloat,
                displayScale: CGFloat, typographyRevision: Int,
                compute: () -> CGFloat) -> CGFloat {
        let key = Key(block: blockKey, digest: digest,
                      width: TimelineHeightKey.quantize(width),
                      displayScale: Self.quantizeScale(displayScale),
                      typographyRevision: typographyRevision)
        if let cached = storage[key] {
            #if DEBUG
            CodePageBuildStats.heightCacheHits += 1
            #endif
            return cached
        }
        #if DEBUG
        CodePageBuildStats.heightCacheMisses += 1
        #endif
        let value = compute()
        storage[key] = value
        order.append(key)
        if order.count > limit {
            let evicted = order.removeFirst()
            storage.removeValue(forKey: evicted)
        }
        return value
    }

    func removeAll() {
        storage.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
    }

    private static func quantizeScale(_ scale: CGFloat) -> CGFloat {
        guard scale.isFinite, scale > 0 else { return 1 }
        return max(1, (scale * 2).rounded() / 2)
    }
}

/// One TextKit 2 block, drawn by this view itself.
///
/// `UITextView` cost 0.8 ms to create and 0.3 ms to assign per block; a row
/// carries six of them, which was most of the 7 ms `codeStack.build` measured
/// on device (the 120 Hz frame budget is 8.3 ms).
///
/// The official renderer has three leaves behind a remote flag
/// (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §1.4, §3 Q1): `MarkdownUITextView`
/// (a `UITextView` subclass, the default), `MarkdownTextView` (a plain
/// `UIView` that self-draws its layout fragments) and
/// `SelectableMarkdownTextView` (the same self-drawn view plus
/// `UITextInteraction` and its own `UITextInput`). This view is the second
/// shape; table cells use it with selection on, and the row's body text is
/// driven by `AssistantCompositeSelectionOverlay`.
final class AssistantMarkdownBlockTextView: UIView, UIGestureRecognizerDelegate {
    private let ownStorage: NSTextContentStorage
    private let ownLayoutManager: NSTextLayoutManager
    private let ownContainer: NSTextContainer

    /// The backing storage, shared with the layout manager. The code card's
    /// streaming highlight path edits it in place, so it is exposed as-is.
    ///
    /// `NSTextContentStorage` creates this storage lazily, and neither its
    /// init-time empty assignment nor a self-assignment is guaranteed to
    /// materialise it: the simulator gates crashed here from a code card that
    /// had never been laid out (run 42538286526, four identical stacks
    /// `AssistantCodeBlockView.apply(tokens:base:)` → this getter). A layout
    /// pass is the one thing that definitely asks the content storage for its
    /// text, so force one before giving up.
    var textStorage: NSTextStorage {
        if let storage = ownStorage.textStorage { return storage }
        ownStorage.attributedString = NSAttributedString(
            attributedString: ownStorage.attributedString ?? NSAttributedString())
        if let storage = ownStorage.textStorage { return storage }
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        if let storage = ownStorage.textStorage { return storage }
        assertionFailure("NSTextContentStorage has no backing text storage")
        return NSTextStorage()
    }

    /// Whether the backing storage exists yet. Callers that can fall back to a
    /// whole-string assignment (the code card's incremental append) must ask
    /// this instead of provoking the materialisation above.
    var hasTextStorage: Bool { ownStorage.textStorage != nil }

    /// What is actually laid out — the storage, not `sourceAttributed`: the
    /// code card appends to the storage without going through the setter.
    /// Go through the getter: `NSTextContentStorage.textStorage` is nil until
    /// it is materialised, and a nil read here silently skipped every glyph
    /// (only the chip overlay, which reads the layout manager, kept drawing).
    private var renderedLength: Int {
        ownStorage.offset(from: ownStorage.documentRange.location,
                          to: ownStorage.documentRange.endLocation)
    }

    /// The string the owner assigned, unchanged. The storage holds a copy
    /// whose link runs are recoloured (see `recolouringLinks`), so the getter
    /// keeps answering what was set — callers diff it against the document to
    /// decide whether a block needs updating.
    private var sourceAttributed: NSAttributedString?
    /// The assigned text's hash, kept per view so the selection overlay can
    /// tell whether a block changed without re-hashing every refresh. Lists
    /// and quotes need a per-item signature: their record digest changes when
    /// a later item streams in, even though the selected item did not.
    private(set) var sourceTextSignature: Int = 0

    var attributedText: NSAttributedString? {
        get { sourceAttributed }
        set {
            sourceAttributed = newValue
            sourceTextSignature = newValue?.string.hashValue ?? 0
            selectionOffsets = nil
            ownStorage.attributedString = Self.recolouringLinks(newValue ?? NSAttributedString())
            setNeedsDisplay()
        }
    }

    /// `UITextView` painted links with `linkTextAttributes` — body colour and
    /// a single underline (`CANONICAL/06-visuals-assets.md`: links are not
    /// blue) — overriding whatever colour the document builder put on the run.
    /// A layout manager draws the run's own colour, so the override has to be
    /// written into the string this view lays out.
    private static func recolouringLinks(_ attributed: NSAttributedString) -> NSAttributedString {
        let full = NSRange(location: 0, length: attributed.length)
        guard attributed.length > 0 else { return attributed }
        var hasLink = false
        attributed.enumerateAttribute(.link, in: full) { value, _, stop in
            if value != nil {
                hasLink = true
                stop.pointee = true
            }
        }
        guard hasLink else { return attributed }
        let copy = NSMutableAttributedString(attributedString: attributed)
        copy.enumerateAttribute(.link, in: full) { value, range, _ in
            guard value != nil else { return }
            copy.addAttributes([
                .foregroundColor: CodePageTheme.markdownTextUIColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: range)
        }
        return copy
    }

    var textLayoutManager: NSTextLayoutManager? { ownLayoutManager }
    var textContainer: NSTextContainer { ownContainer }

    /// Set by the owner when it wants a non-default URL router.
    var openLink: ((URL) -> Void)?

    private var textInteractionEnabled = false
    private var linkTapRecognizer: LinkTapRecognizer?
    private var lastOpened: (url: URL, at: TimeInterval)?
    private var lastMeasuredWidth: CGFloat = -1
    private var lastContainerSize: CGSize = .zero

    /// Selection in UTF-16 offsets; `nil` when nothing is selected.
    private var selectionOffsets: (start: Int, end: Int)?
    private weak var textInputDelegateStorage: UITextInputDelegate?
    private lazy var textTokenizer: UITextInputStringTokenizer = {
        let tokenizer = SelectableMarkdownTextTokenizer(textInput: self)
        tokenizer.surface = self
        return tokenizer
    }()

    init(interactive: Bool = false) {
        let storage = NSTextContentStorage()
        let layout = NSTextLayoutManager()
        let container = NSTextContainer(
            size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.textContainer = container
        storage.addTextLayoutManager(layout)
        // Materialise the backing storage up front: `NSTextContentStorage`
        // creates it lazily, and the code card edits it before any
        // `attributedText` has been assigned. Without this the getter would
        // hand out a detached copy (edits never reach the layout) and the
        // next insert would throw an NSRangeException.
        storage.attributedString = NSAttributedString()
        ownStorage = storage
        ownLayoutManager = layout
        ownContainer = container
        super.init(frame: .zero)
        // Links are body-coloured and underlined, not the system blue: the
        // official `MarkdownTextLayout` answers this same delegate method and
        // nothing else (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §1.1/§1.2).
        layout.delegate = self
        #if DEBUG
        CodePageBuildStats.textViewCreations += 1
        #endif
        isUserInteractionEnabled = interactive
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        container.widthTracksTextView = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - Drawing

    override func draw(_ rect: CGRect) {
        guard let context = UIGraphicsGetCurrentContext() else { return }
        // The selection highlight is not drawn here: `UITextInteraction`
        // paints it (and the handles) from `selectionRects(for:)`. Filling the
        // rects here too doubled the alpha and read as a black band.
        guard renderedLength > 0 else { return }
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        ownLayoutManager.enumerateTextLayoutFragments(
            from: ownLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            context.saveGState()
            context.translateBy(x: fragment.layoutFragmentFrame.minX,
                                y: fragment.layoutFragmentFrame.minY)
            for line in fragment.textLineFragments {
                line.draw(at: line.typographicBounds.origin, in: context)
            }
            context.restoreGState()
            return true
        }
    }

    // MARK: - Interaction

    /// Single-block selection: links tap, long press selects, and the edit
    /// menu copies. Table cell text views use this; the Code row's body text
    /// is driven by `AssistantCompositeSelectionOverlay` instead.
    ///
    /// `allowsSelection: false` keeps the link taps and skips the selection
    /// layer entirely — no long press, no handles, no edit menu. The thinking
    /// detail uses it: selecting there squared the iOS 26 sheet's corners
    /// (pp 2026-11-15), and the page forbids selection instead.
    func enableTextInteraction(allowsSelection: Bool = true) {
        guard !textInteractionEnabled else { return }
        textInteractionEnabled = true
        isUserInteractionEnabled = true
        if openLink == nil {
            openLink = { url in
                guard let scheme = url.scheme?.lowercased(),
                      ["http", "https", "mailto", "tel"].contains(scheme) else {
                    return
                }
                UIApplication.shared.open(url)
            }
        }
        let tap = LinkTapRecognizer(target: self, action: #selector(handleLinkTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        // UITextView semantics: a link tap waits until UIKit has ruled out a
        // double tap. Without the wait, the first tap of a double tap opened a
        // link chip before the interaction could select the word under it.
        let doubleTapGate = UITapGestureRecognizer(target: nil, action: nil)
        doubleTapGate.numberOfTapsRequired = 2
        doubleTapGate.cancelsTouchesInView = false
        doubleTapGate.delegate = self
        addGestureRecognizer(doubleTapGate)
        tap.require(toFail: doubleTapGate)
        addGestureRecognizer(tap)
        linkTapRecognizer = tap
        guard allowsSelection else { return }
        // The official selectable leaf is this view plus
        // `UITextInteraction` and its own `UITextInput`
        // (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §1.4); the interaction
        // brings word selection, the loupe, the drag handles and the edit
        // menu, and talks to the text through `UITextInput`.
        let interaction = UITextInteraction(for: .nonEditable)
        interaction.textInput = self
        addInteraction(interaction)
        textSelectionInteraction = interaction
    }

    private var textSelectionInteraction: UITextInteraction?

    #if DEBUG
    /// The M3 gate's table check: a cell text view counts as selectable only
    /// after `enableTextInteraction` installed the system interaction.
    var debugHasTextInteraction: Bool { textSelectionInteraction != nil }
    #endif

    @discardableResult
    func openLink(at point: CGPoint) -> Bool {
        guard textInteractionEnabled,
              let index = characterIndex(at: point),
              let attributed = attributedText,
              attributed.length > 0 else { return false }
        let clamped = min(max(index, 0), attributed.length - 1)
        guard let url = attributed.attribute(.link, at: clamped,
                                             effectiveRange: nil) as? URL
        else { return false }
        open(url)
        return true
    }

    @objc private func handleLinkTap(_ recognizer: UITapGestureRecognizer) {
        // The official tap recognizer only begins when the touch is a tap,
        // not the touch-up that ends a long press (press < 0.5 s,
        // `EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §Q6). Selection and its
        // dismissal belong to `UITextInteraction`; this handler only opens
        // links.
        if let link = recognizer as? LinkTapRecognizer, !link.isQuickTap { return }
        _ = openLink(at: recognizer.location(in: self))
    }

    /// Dismiss the selection and give up first responder.
    func endSelection() {
        if selectionOffsets != nil { selectedTextRange = nil }
        if isFirstResponder { resignFirstResponder() }
    }

    /// Resolve a tap to a character index by walking the laid-out lines. The
    /// line fragment answers in its own coordinates, so the point is rebased
    /// twice: fragment origin, then the line's typographic origin.
    ///
    /// A point is not always inside a glyph's box: the trailing area after a
    /// line's last glyph and the leading between two lines are both inside the
    /// block. The old exact-hit test returned nil there, and the interaction's
    /// fallback resolved that to the document start/end — so a tap beside a
    /// line selected the block's first word or its last (pp 2026-11-08).
    /// Clamp the point into the nearest line instead.
    private func characterIndex(at point: CGPoint) -> Int? {
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        var best: (vertical: CGFloat, horizontal: CGFloat, index: Int)?
        ownLayoutManager.enumerateTextLayoutFragments(
            from: ownLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            // `characterIndex(for:)` answers in the line fragment's own
            // attributed string (the paragraph), so the line's start offset is
            // already inside it; adding `line.characterRange.location` as well
            // pushed every line after the first one forward by its own start
            // offset — the selection landed on later text or clamped away
            // (pp 2026-11-08). Convert with the fragment's document offset.
            let fragmentStart = ownLayoutManager.offset(
                from: ownLayoutManager.documentRange.location,
                to: fragment.rangeInElement.location)
            for line in fragment.textLineFragments {
                let origin = CGPoint(
                    x: fragment.layoutFragmentFrame.minX + line.typographicBounds.minX,
                    y: fragment.layoutFragmentFrame.minY + line.typographicBounds.minY)
                let box = CGRect(origin: origin, size: line.typographicBounds.size)
                let verticalGap = max(box.minY - point.y, point.y - box.maxY, 0)
                let horizontalGap = max(box.minX - point.x, point.x - box.maxX, 0)
                let local = CGPoint(
                    x: min(max(point.x, box.minX), box.maxX) - origin.x,
                    y: min(max(point.y, box.minY), box.maxY) - origin.y)
                let index = fragmentStart + line.characterIndex(for: local)
                if let current = best {
                    // The nearest line vertically wins; inside the line's own
                    // band, the nearest horizontally decides between the end of
                    // the previous line and the start of the next.
                    if verticalGap < current.vertical - 0.5
                        || (abs(verticalGap - current.vertical) <= 0.5
                            && horizontalGap < current.horizontal) {
                        best = (verticalGap, horizontalGap, index)
                    }
                } else {
                    best = (verticalGap, horizontalGap, index)
                }
            }
            return true
        }
        return best?.index
    }

    /// Both the system link action and the fallback tap can fire for one tap;
    /// keep the URL open once.
    private func open(_ url: URL) {
        let now = Date.timeIntervalSinceReferenceDate
        if let lastOpened, lastOpened.url == url, now - lastOpened.at < 0.4 {
            return
        }
        lastOpened = (url, now)
        openLink?(url)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldReceive touch: UITouch) -> Bool {
        // The window-level catcher exists only to collapse a selection when a
        // tap lands outside this block. Receiving in-block touches made it
        // recognize on the first tap of a double tap and cancel the
        // interaction's word-selection gesture, so it only takes outside ones.
        if gestureRecognizer === outsideTapRecognizer {
            return !bounds.contains(touch.location(in: self))
        }
        return true
    }

    // MARK: - Selection

    private var textLength: Int { sourceAttributed?.length ?? 0 }

    private func location(atOffset offset: Int) -> NSTextLocation? {
        ownStorage.location(ownStorage.documentRange.location, offsetBy: offset)
    }

    private func offset(of location: NSTextLocation) -> Int {
        ownStorage.offset(from: ownStorage.documentRange.location, to: location)
    }

    /// Segment rectangles for `[start, end)`, the same enumeration the reveal
    /// mask uses.
    func selectionFrames(from start: Int, to end: Int) -> [CGRect] {
        guard end > start,
              let a = location(atOffset: start),
              let b = location(atOffset: end),
              let range = NSTextRange(location: a, end: b) else { return [] }
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        var frames: [CGRect] = []
        ownLayoutManager.enumerateTextSegments(in: range, type: .standard, options: []) {
            _, frame, _, _ in
            frames.append(frame)
            return true
        }
        return frames
    }

    private func characterFrame(at offset: Int) -> CGRect? {
        guard offset >= 0, offset < textLength,
              let a = location(atOffset: offset),
              let b = location(atOffset: offset + 1),
              let range = NSTextRange(location: a, end: b) else { return nil }
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        var frame = CGRect.zero
        ownLayoutManager.enumerateTextSegments(in: range, type: .standard, options: []) {
            _, rect, _, _ in
            frame = rect
            return false
        }
        return frame.isEmpty ? nil : frame
    }

    private func caretFrame(at offset: Int) -> CGRect? {
        let clamped = min(max(offset, 0), textLength)
        if clamped < textLength, let rect = characterFrame(at: clamped) {
            return CGRect(x: rect.minX, y: rect.minY, width: 2, height: rect.height)
        }
        if clamped > 0, let rect = characterFrame(at: clamped - 1) {
            return CGRect(x: rect.maxX, y: rect.minY, width: 2, height: rect.height)
        }
        return nil
    }

    private func wordRange(at offset: Int) -> UITextRange? {
        guard textLength > 0 else { return nil }
        let clamped = min(max(offset, 0), textLength - 1)
        let position = MarkdownTextOffsetPosition(clamped)
        if let range = textTokenizer.rangeEnclosingPosition(
            position, with: .word, inDirection: .storage(.forward)) as? MarkdownTextOffsetRange,
           range.startOffset != range.endOffset {
            return range
        }
        return MarkdownTextOffsetRange(clamped, min(clamped + 1, textLength))
    }

    private func notifySelectionChanged() {
        textInputDelegateStorage?.selectionWillChange(self)
        textInputDelegateStorage?.selectionDidChange(self)
    }

    override var canBecomeFirstResponder: Bool { textInteractionEnabled }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            installOutsideTapRecognizer()
        }
        return became
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        selectionOffsets = nil
        removeOutsideTapRecognizer()
        restoreAncestorClipping()
        return resigned
    }

    /// While a block is first responder, a tap almost anywhere else should
    /// collapse its selection — the message list has no other owner for that
    /// gesture, so the catcher lives on the window and ignores touches that
    /// land on this view.
    private var outsideTapRecognizer: UITapGestureRecognizer?

    private func installOutsideTapRecognizer() {
        guard outsideTapRecognizer == nil, let window else { return }
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleOutsideTap(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        window.addGestureRecognizer(tap)
        outsideTapRecognizer = tap
    }

    private func removeOutsideTapRecognizer() {
        if let outsideTapRecognizer {
            outsideTapRecognizer.view?.removeGestureRecognizer(outsideTapRecognizer)
        }
        outsideTapRecognizer = nil
    }

    @objc private func handleOutsideTap(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: self)
        guard !bounds.contains(point) else { return }
        endSelection()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil {
            removeOutsideTapRecognizer()
            restoreAncestorClipping()
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(copy(_:)) {
            guard let selectionOffsets else { return false }
            return selectionOffsets.end > selectionOffsets.start
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        guard let selectionOffsets, selectionOffsets.end > selectionOffsets.start,
              let source = sourceAttributed else { return }
        let range = NSRange(location: selectionOffsets.start,
                            length: selectionOffsets.end - selectionOffsets.start)
        // Official copy: the attributed substring when the rendered string
        // matches the source, cleaned of attachment placeholders and word
        // joiners; the clipboard carries both `public.html` and
        // `public.utf8-plain-text` (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md`
        // §Q6).
        let plain = Self.cleanedPlainText(source.attributedSubstring(from: range))
        let html = Self.htmlRepresentation(of: source, range: range)
        UIPasteboard.general.items = [[
            "public.html": "<meta charset=\"utf-8\">" + html,
            "public.utf8-plain-text": plain,
        ]]
        // A text view drops the selection once an edit action runs; the
        // interaction here does not, so do it ourselves (the official app
        // dismisses the selection after Copy too).
        endSelection()
    }

    private static func cleanedPlainText(_ text: NSAttributedString) -> String {
        var plain = text.string
        plain = plain.replacingOccurrences(of: "\u{FFFC}", with: "")
        plain = plain.replacingOccurrences(of: "\u{2060}", with: "")
        plain = plain.replacingOccurrences(of: "\u{00A0}", with: " ")
        return plain
    }

    /// Minimal HTML for the clipboard: paragraphs by newline, then bold /
    /// italic / inline code / links on the runs.
    private static func htmlRepresentation(of source: NSAttributedString,
                                           range: NSRange) -> String {
        let ns = source.string as NSString
        var html = ""
        var cursor = range.location
        let end = range.location + range.length
        while cursor < end {
            var lineEnd = cursor
            while lineEnd < end, ns.character(at: lineEnd) != 10 { lineEnd += 1 }
            let lineRange = NSRange(location: cursor, length: lineEnd - cursor)
            if lineRange.length > 0 {
                html += "<p>" + htmlInline(of: source, range: lineRange) + "</p>"
            }
            cursor = lineEnd + 1
        }
        return html
    }

    private static func htmlInline(of source: NSAttributedString, range: NSRange) -> String {
        let ns = source.string as NSString
        var out = ""
        source.enumerateAttributes(in: range, options: []) { attributes, runRange, _ in
            var piece = escapingHTML(ns.substring(with: runRange))
            if let url = attributes[.link] as? URL {
                piece = "<a href=\"\(url.absoluteString)\">\(piece)</a>"
            }
            if attributes[.assistantInlineCodeChip] != nil {
                piece = "<code>\(piece)</code>"
            }
            if let font = attributes[.font] as? UIFont {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.traitBold) { piece = "<strong>\(piece)</strong>" }
                if traits.contains(.traitItalic) { piece = "<em>\(piece)</em>" }
            }
            out += piece
        }
        return out
    }

    private static func escapingHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: - Selection clipping

    /// Views whose `clipsToBounds` this view relaxed so the system's
    /// selection handles can hang past the text column. The chat cell clips
    /// its content view (needed while a streaming row is shorter than its
    /// content), and that clip sits exactly on the text's left edge, so a
    /// start-of-line handle was cut in half. Only relaxed while something is
    /// selected and restored when the selection goes away.
    private var relaxedClippingViews: [UIView] = []

    /// Table cells are inside the table's horizontal `UIScrollView`. Relaxing
    /// that scroll view's clip while a cell is selected would let the table's
    /// hidden columns paint outside the card, so those views leave every
    /// scroll view's clip alone.
    var keepsScrollViewClipping = false

    private func relaxAncestorClipping() {
        guard relaxedClippingViews.isEmpty else { return }
        var current = superview
        while let view = current {
            if view.clipsToBounds,
               !(keepsScrollViewClipping && view is UIScrollView) {
                view.clipsToBounds = false
                relaxedClippingViews.append(view)
            }
            current = view.superview
        }
    }

    private func restoreAncestorClipping() {
        for view in relaxedClippingViews { view.clipsToBounds = true }
        relaxedClippingViews.removeAll()
    }

    // MARK: - Tokenizer support

    fileprivate var markdownTextLength: Int { renderedLength }

    fileprivate func markdownCharacter(at offset: Int) -> unichar {
        let text = (sourceAttributed?.string ?? "") as NSString
        guard offset >= 0, offset < text.length else { return 0 }
        return text.character(at: offset)
    }

    /// Character offsets where a laid-out line starts, from the same layout
    /// the glyphs come from.
    fileprivate func markdownLineStartOffsets() -> [Int] {
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        var starts: [Int] = []
        ownLayoutManager.enumerateTextLayoutFragments(
            from: ownLayoutManager.documentRange.location,
            options: [.ensuresLayout]
        ) { fragment in
            for line in fragment.textLineFragments {
                let start = line.characterRange.location
                if starts.last != start { starts.append(start) }
            }
            return true
        }
        return starts
    }

    // MARK: - Chip overlay

    /// The inline-code chip background is painted by the overlay in
    /// `AssistantMarkdownTextBlockView`, not here (`draw(_:)` is clipped to the
    /// view's bounds, which cut the chip's 4 pt padding off a line start).
    weak var chipOverlay: AssistantInlineCodeChipOverlayView?

    override func setNeedsDisplay() {
        super.setNeedsDisplay()
        chipOverlay?.setNeedsDisplay()
    }

    override func setNeedsDisplay(_ rect: CGRect) {
        super.setNeedsDisplay(rect)
        chipOverlay?.setNeedsDisplay()
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previous) {
            setNeedsDisplay()
        }
    }

    // MARK: - Measurement

    /// Give the container the row width without laying the text out. The block
    /// height comes from `AssistantMarkdownTextLayout.height`, which already
    /// laid the text out at this width; laying it out again here would price
    /// every text block twice. The view lays out once, when it first draws.
    func prepareLayout(width: CGFloat) {
        guard width > 0, width.isFinite else { return }
        let target = CGSize(width: width, height: CGFloat.greatestFiniteMagnitude)
        if ownContainer.size != target {
            ownContainer.size = target
            lastContainerSize = target
        }
    }

    func measuredHeight(width: CGFloat, displayScale: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite,
              renderedLength > 0 else { return 0 }
        prepareLayout(width: width)
        ownLayoutManager.ensureLayout(for: ownLayoutManager.documentRange)
        let used = ownLayoutManager.usageBoundsForTextContainer.maxY
        guard used.isFinite, used > 0 else { return 0 }
        let scale = displayScale > 0 && displayScale.isFinite ? displayScale : 1
        return ceil(used * scale) / scale
    }

    override var intrinsicContentSize: CGSize {
        guard bounds.width > 0, renderedLength > 0 else {
            return CGSize(width: UIView.noIntrinsicMetric, height: 0)
        }
        return CGSize(width: UIView.noIntrinsicMetric,
                      height: measuredHeight(width: bounds.width,
                                             displayScale: traitCollection.displayScale))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if abs(bounds.width - lastMeasuredWidth) > 0.5 {
            lastMeasuredWidth = bounds.width
            invalidateIntrinsicContentSize()
        }
        // The code card resizes the container directly; redraw when it moves.
        if ownContainer.size != lastContainerSize {
            lastContainerSize = ownContainer.size
            setNeedsDisplay()
        }
    }
}

// MARK: - UITextInput

extension AssistantMarkdownBlockTextView: UITextInput {
    var selectedTextRange: UITextRange? {
        get {
            guard let selectionOffsets else { return nil }
            return MarkdownTextOffsetRange(selectionOffsets.start, selectionOffsets.end)
        }
        set {
            if let range = newValue as? MarkdownTextOffsetRange {
                selectionOffsets = (range.startOffset, range.endOffset)
            } else if newValue == nil {
                selectionOffsets = nil
            }
            if let selectionOffsets, selectionOffsets.end > selectionOffsets.start {
                relaxAncestorClipping()
            } else {
                restoreAncestorClipping()
            }
            setNeedsDisplay()
            notifySelectionChanged()
        }
    }

    var markedTextRange: UITextRange? { nil }

    var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { nil }
        set {}
    }

    var inputDelegate: UITextInputDelegate? {
        get { textInputDelegateStorage }
        set { textInputDelegateStorage = newValue }
    }

    var tokenizer: UITextInputTokenizer { textTokenizer }

    var beginningOfDocument: UITextPosition { MarkdownTextOffsetPosition(0) }

    var endOfDocument: UITextPosition { MarkdownTextOffsetPosition(textLength) }

    var textInputView: UIView { self }

    var hasText: Bool { textLength > 0 }

    func text(in range: UITextRange) -> String? {
        guard let range = range as? MarkdownTextOffsetRange,
              range.startOffset >= 0, range.endOffset <= textLength else { return nil }
        return ((sourceAttributed?.string ?? "") as NSString).substring(
            with: NSRange(location: range.startOffset,
                          length: range.endOffset - range.startOffset))
    }

    // Read-only: the block never accepts edits, but the protocol requires the
    // entry points.
    func replace(_ range: UITextRange, withText text: String) {}

    func insertText(_ text: String) {}

    func deleteBackward() {}

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {}

    func unmarkText() {}

    func position(within range: UITextRange,
                  farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let range = range as? MarkdownTextOffsetRange else { return nil }
        let forward = direction == .right || direction == .down
        return MarkdownTextOffsetPosition(forward ? range.endOffset : range.startOffset)
    }

    func characterRange(byExtending position: UITextPosition,
                        in direction: UITextLayoutDirection) -> UITextRange? {
        guard let p = position as? MarkdownTextOffsetPosition else { return nil }
        let forward = direction == .right || direction == .down
        let other = min(max(p.offset + (forward ? 1 : -1), 0), textLength)
        return MarkdownTextOffsetRange(p.offset, other)
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let p = position as? MarkdownTextOffsetPosition else { return nil }
        return MarkdownTextOffsetPosition(min(max(p.offset + offset, 0), textLength))
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection,
                  offset: Int) -> UITextPosition? {
        let backwards = direction == .left || direction == .up
        return self.position(from: position, offset: backwards ? -offset : offset)
    }

    func offset(from: UITextPosition, to: UITextPosition) -> Int {
        guard let a = from as? MarkdownTextOffsetPosition,
              let b = to as? MarkdownTextOffsetPosition else { return 0 }
        return b.offset - a.offset
    }

    func textRange(from: UITextPosition, to: UITextPosition) -> UITextRange? {
        guard let a = from as? MarkdownTextOffsetPosition,
              let b = to as? MarkdownTextOffsetPosition else { return nil }
        return MarkdownTextOffsetRange(a.offset, b.offset)
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? MarkdownTextOffsetPosition,
              let b = other as? MarkdownTextOffsetPosition else { return .orderedSame }
        if a.offset < b.offset { return .orderedAscending }
        if a.offset > b.offset { return .orderedDescending }
        return .orderedSame
    }

    func firstRect(for range: UITextRange) -> CGRect {
        guard let range = range as? MarkdownTextOffsetRange else { return .zero }
        if let first = selectionFrames(from: range.startOffset, to: range.endOffset).first {
            return convert(first, to: nil)
        }
        if let caret = caretFrame(at: range.startOffset) {
            return convert(caret, to: nil)
        }
        return .zero
    }

    func caretRect(for position: UITextPosition) -> CGRect {
        guard let p = position as? MarkdownTextOffsetPosition,
              let caret = caretFrame(at: p.offset) else { return .zero }
        return caret
    }

    func closestPosition(to point: CGPoint) -> UITextPosition? {
        if let index = characterIndex(at: point) {
            return MarkdownTextOffsetPosition(min(max(index, 0), textLength))
        }
        return MarkdownTextOffsetPosition(point.y > bounds.height / 2 ? textLength : 0)
    }

    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        guard let limit = range as? MarkdownTextOffsetRange,
              let closest = closestPosition(to: point) as? MarkdownTextOffsetPosition else {
            return closestPosition(to: point)
        }
        return MarkdownTextOffsetPosition(
            min(max(closest.offset, limit.startOffset), limit.endOffset))
    }

    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        guard let range = range as? MarkdownTextOffsetRange else { return [] }
        let frames = selectionFrames(from: range.startOffset, to: range.endOffset)
        return frames.enumerated().map { index, frame in
            MarkdownTextSelectionRect(rect: frame,
                                      containsStart: index == 0,
                                      containsEnd: index == frames.count - 1)
        }
    }

    func characterRange(at point: CGPoint) -> UITextRange? {
        guard let index = characterIndex(at: point) else { return nil }
        return wordRange(at: index)
    }

    func baseWritingDirection(for position: UITextPosition,
                              in direction: UITextStorageDirection) -> UITextWritingDirection {
        effectiveUserInterfaceLayoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
    }

    func setBaseWritingDirection(_ writingDirection: UITextWritingDirection,
                                 for range: UITextRange) {}
}

/// Positions are UTF-16 offsets into the block's string; the official
/// `SelectableMarkdownTextView` wraps its offsets the same way (`OffsetPosition`
/// / `OffsetRange`, `EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §1.4).
final class MarkdownTextOffsetPosition: UITextPosition {
    let offset: Int
    init(_ offset: Int) { self.offset = offset }
}

final class MarkdownTextOffsetRange: UITextRange {
    let startOffset: Int
    let endOffset: Int
    init(_ start: Int, _ end: Int) {
        startOffset = min(start, end)
        endOffset = max(start, end)
    }
    override var start: UITextPosition { MarkdownTextOffsetPosition(startOffset) }
    override var end: UITextPosition { MarkdownTextOffsetPosition(endOffset) }
    override var isEmpty: Bool { startOffset == endOffset }
}

final class MarkdownTextSelectionRect: UITextSelectionRect {
    private let frame: CGRect
    private let startsHere: Bool
    private let endsHere: Bool
    init(rect: CGRect, containsStart: Bool, containsEnd: Bool) {
        frame = rect
        startsHere = containsStart
        endsHere = containsEnd
    }
    override var rect: CGRect { frame }
    override var containsStart: Bool { startsHere }
    override var containsEnd: Bool { endsHere }
    override var writingDirection: UITextWritingDirection { .leftToRight }
    override var isVertical: Bool { false }
}


// MARK: - NSTextLayoutManagerDelegate

extension AssistantMarkdownBlockTextView: NSTextLayoutManagerDelegate {
    /// The rendering pass asks for link attributes here. Without an answer it
    /// draws links in the system link colour, whatever the string carries.
    func textLayoutManager(
        _ textLayoutManager: NSTextLayoutManager,
        renderingAttributesForLink link: Any,
        at location: NSTextLocation,
        defaultAttributes renderingAttributes: [NSAttributedString.Key: Any] = [:]
    ) -> [NSAttributedString.Key: Any]? {
        // Every tappable link shares one look (pp 2026-11-22): the tunable
        // link ink and the official underline. The URL only decides where a
        // tap goes (in-app preview vs the browser), not how the link draws.
        return [.foregroundColor: CodePageTheme.linkTextUIColor,
                .underlineStyle: NSUnderlineStyle.single.rawValue]
    }
}


/// Official tokenizer shape (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §Q6):
/// sentence and paragraph end at newlines, line boundaries come from the laid
/// out fragments, word defers to the system tokenizer with a fallback, and
/// character/document stay on the system implementation.
final class SelectableMarkdownTextTokenizer: UITextInputStringTokenizer {
    weak var surface: AssistantMarkdownBlockTextView?

    private var textLength: Int { surface?.markdownTextLength ?? 0 }

    private func isForward(_ direction: UITextDirection) -> Bool {
        if direction == UITextDirection.storage(.backward) { return false }
        if direction == UITextDirection.layout(.left) { return false }
        if direction == UITextDirection.layout(.up) { return false }
        return true
    }

    private func character(at offset: Int) -> unichar {
        surface?.markdownCharacter(at: offset) ?? 0
    }

    private func isBreak(atEndOf offset: Int) -> Bool {
        offset <= 0 ? true : character(at: offset - 1) == 10
    }

    private func paragraphBounds(around offset: Int) -> (start: Int, end: Int) {
        let length = textLength
        var start = min(max(offset, 0), length)
        while start > 0, character(at: start - 1) != 10 { start -= 1 }
        var end = min(max(offset, 0), length)
        while end < length, character(at: end) != 10 { end += 1 }
        return (start, end)
    }

    private func nextParagraphBoundary(after offset: Int) -> Int? {
        let length = textLength
        var position = max(offset, 0)
        while position < length {
            position += 1
            if isBreak(atEndOf: position) { return position }
        }
        return length > offset ? length : nil
    }

    private func previousParagraphBoundary(before offset: Int) -> Int? {
        var position = min(max(offset, 0), textLength)
        while position > 0 {
            if isBreak(atEndOf: position) { return position }
            position -= 1
        }
        return offset > 0 ? 0 : nil
    }

    override func isPosition(_ position: UITextPosition,
                             atBoundary granularity: UITextGranularity,
                             inDirection direction: UITextDirection) -> Bool {
        guard let offset = (position as? MarkdownTextOffsetPosition)?.offset else { return false }
        switch granularity {
        case .sentence, .paragraph:
            return isBreak(atEndOf: offset) || offset == textLength
        case .line:
            return surface?.markdownLineStartOffsets().contains(offset) ?? false
        case .word:
            return super.isPosition(position, atBoundary: granularity, inDirection: direction)
        default:
            return super.isPosition(position, atBoundary: granularity, inDirection: direction)
        }
    }

    override func position(from position: UITextPosition,
                           toBoundary granularity: UITextGranularity,
                           inDirection direction: UITextDirection) -> UITextPosition? {
        guard let offset = (position as? MarkdownTextOffsetPosition)?.offset else { return nil }
        switch granularity {
        case .sentence, .paragraph:
            let boundary = isForward(direction)
                ? nextParagraphBoundary(after: offset)
                : previousParagraphBoundary(before: offset)
            return boundary.map(MarkdownTextOffsetPosition.init)
        case .line:
            let starts = surface?.markdownLineStartOffsets() ?? []
            let candidate = isForward(direction)
                ? starts.first(where: { $0 > offset })
                : starts.last(where: { $0 < offset })
            return candidate.map(MarkdownTextOffsetPosition.init)
        case .word:
            return super.position(from: position, toBoundary: granularity, inDirection: direction)
                ?? MarkdownTextOffsetPosition(offset)
        default:
            return super.position(from: position, toBoundary: granularity, inDirection: direction)
        }
    }

    override func rangeEnclosingPosition(_ position: UITextPosition,
                                         with granularity: UITextGranularity,
                                         inDirection direction: UITextDirection) -> UITextRange? {
        guard let offset = (position as? MarkdownTextOffsetPosition)?.offset else { return nil }
        switch granularity {
        case .sentence, .paragraph:
            let bounds = paragraphBounds(around: offset)
            return MarkdownTextOffsetRange(bounds.start, bounds.end)
        case .line:
            let starts = surface?.markdownLineStartOffsets() ?? []
            guard let index = starts.lastIndex(where: { $0 <= offset }) else { return nil }
            let start = starts[index]
            let end = index + 1 < starts.count ? starts[index + 1] : textLength
            return MarkdownTextOffsetRange(start, max(start, end))
        case .word:
            return super.rangeEnclosingPosition(position, with: granularity, inDirection: direction)
                ?? MarkdownTextOffsetRange(offset, min(offset + 1, textLength))
        default:
            return super.rangeEnclosingPosition(position, with: granularity, inDirection: direction)
        }
    }
}

/// A one-tap recognizer that remembers how long its touch was held. The
/// official link tap begins only when the press is shorter than 0.5 s
/// (`gestureRecognizerShouldBegin:` → `systemUptime − touchDownTime < 0.5`,
/// `EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §Q6); a longer press belongs to
/// the selection interaction.
final class LinkTapRecognizer: UITapGestureRecognizer {
    private var touchDownAt: TimeInterval?
    private(set) var lastTouchDuration: TimeInterval = 0

    /// True for a plain quick tap, not the tail of a long press.
    var isQuickTap: Bool { lastTouchDuration < 0.5 }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let timestamp = touches.first?.timestamp { touchDownAt = timestamp }
        lastTouchDuration = 0
        super.touchesBegan(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        if let timestamp = touches.first?.timestamp, let down = touchDownAt {
            lastTouchDuration = timestamp - down
        }
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        touchDownAt = nil
        super.touchesCancelled(touches, with: event)
    }
}

// MARK: - Composite selection support

/// Geometry the row-level `AssistantCompositeSelectionOverlay` needs from one
/// block. These wrappers keep the block's internal selection state private
/// while the overlay maps a point or a flattened offset onto it.
extension AssistantMarkdownBlockTextView {
    /// UTF-16 length of the block's source string.
    var compositeTextLength: Int { textLength }

    /// Character offset under a point in the block's own coordinates.
    func compositeCharacterIndex(at point: CGPoint) -> Int? {
        characterIndex(at: point)
    }

    /// Caret rectangle in the block's own coordinates.
    func compositeCaretFrame(at offset: Int) -> CGRect? {
        caretFrame(at: offset)
    }

    /// Word range (local UTF-16 offsets) under a character offset.
    func compositeWordRange(at offset: Int) -> UITextRange? {
        wordRange(at: offset)
    }

    /// Link URL under a point in the block's own coordinates.
    func compositeLink(at point: CGPoint) -> URL? {
        guard let index = characterIndex(at: point),
              let source = sourceAttributed, source.length > 0 else { return nil }
        let clamped = min(max(index, 0), source.length - 1)
        return source.attribute(.link, at: clamped, effectiveRange: nil) as? URL
    }

    /// Raw source text for a local range. Used by the overlay's `text(in:)`,
    /// where the length must match the UTF-16 offsets exactly (copy output is
    /// the cleaned form below).
    func compositeSubstring(for range: NSRange) -> String? {
        guard let source = sourceAttributed,
              range.location >= 0,
              NSMaxRange(range) <= source.length else { return nil }
        return (source.string as NSString).substring(with: range)
    }

    /// Clipboard plain text for a local range, cleaned exactly like the
    /// single-block copy path.
    func compositePlainText(for range: NSRange) -> String {
        guard let source = sourceAttributed,
              range.location >= 0,
              NSMaxRange(range) <= source.length else { return "" }
        return Self.cleanedPlainText(source.attributedSubstring(from: range))
    }

    /// Clipboard HTML for a local range, using the single-block formatter.
    func compositeHTML(for range: NSRange) -> String {
        guard let source = sourceAttributed,
              range.location >= 0,
              NSMaxRange(range) <= source.length else { return "" }
        return Self.htmlRepresentation(of: source, range: range)
    }
}

#endif
