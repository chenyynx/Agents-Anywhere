#if canImport(UIKit)
import SwiftUI
import Textual
import UIKit

/// A static assistant reply prepared for the TextKit 2 cell.
///
/// M3 renders the structures the product actually emits: paragraphs and
/// headings (M2), unordered/ordered lists with nesting, and block quotes.
/// Code blocks, tables and attachments still make the whole row fall back to
/// the hosting path until their own M3 steps land; a half-rendered reply would
/// show a mix of two visual systems.
struct AssistantMarkdownDocument {
    let blocks: [AssistantMarkdownBlock]
    /// One entry per top-level block: its `MarkdownBlockSnapshot` index. The
    /// legacy renderer puts `VStack(spacing: 12)` between snapshots, while
    /// blocks inside one snapshot use Textual's collapsed margins.
    let blockGroups: [Int]
    let plainTextLength: Int
    /// The official Markdown block gap for the Code page (16 pt,
    /// CANONICAL/05-layout-scroll.md §3.4, `0x10170a9c8`). `nil` keeps AA's
    /// Chat margins: the collapsed paragraph/code margins and the 12 pt
    /// snapshot gap. The Code document uses one uniform gap, as the official
    /// Markdown renderer does.
    var blockSpacing: CGFloat? = nil
    /// The resolved official Code-page roles (heading line heights, inline-code
    /// size, list indent). `nil` keeps the Chat scheme unchanged.
    var codeRoles: CodePageMarkdownRoles? = nil
    /// Stable identity of each top-level block, in document order:
    /// `"<snapshot id>:<block index>"`. A block keeps its key while its
    /// snapshot id and position survive a streaming batch, so the renderer can
    /// reuse the view instead of rebuilding the stack. Empty for documents
    /// built outside the snapshot pipeline (the incremental path then falls
    /// back to a full rebuild rather than guessing identities).
    var blockKeys: [String] = []
    /// Content version of each top-level block: the snapshot's digest. A block
    /// with an unchanged key and digest does not need to be measured again.
    var blockDigests: [Int] = []

    /// Recursive kind census. The gate asserts the fixture really produced the
    /// structures it claims to exercise, not just a paragraph that happened to
    /// pass the height check.
    /// Character total the reveal timeline anchors on (see
    /// `AssistantMarkdownBlock.characterCount`).
    var revealCharacterCount: Int {
        blocks.reduce(0) { $0 + $1.characterCount }
    }

    var blockCounts: [String: Int] {
        var counts: [String: Int] = [:]
        func walk(_ blocks: [AssistantMarkdownBlock]) {
            for block in blocks {
                switch block {
                case .text:
                    counts["text", default: 0] += 1
                case .list(let list):
                    counts["list", default: 0] += 1
                    for item in list.items { walk(item.blocks) }
                case .quote(let quote):
                    counts["quote", default: 0] += 1
                    walk(quote.blocks)
                case .code:
                    counts["code", default: 0] += 1
                case .table:
                    counts["table", default: 0] += 1
                case .image:
                    counts["image", default: 0] += 1
                case .math:
                    counts["math", default: 0] += 1
                case .divider:
                    counts["divider", default: 0] += 1
                }
            }
        }
        walk(blocks)
        return counts
    }
}

/// A running-text block. `headingLevel` is kept because Textual gives headings
/// an 8pt bottom margin while body paragraphs have none.
struct AssistantTextBlock {
    let attributed: NSAttributedString
    let headingLevel: Int?
}

/// Block tree mirroring Textual's `BlockContent`. Nested lists and quotes are
/// containers, not flattened markers, because the product's indentation,
/// marker column and quote rule all depend on the parent column's width.
enum AssistantMarkdownBlock {
    case text(AssistantTextBlock)
    case list(AssistantListBlock)
    case quote(AssistantQuoteBlock)
    case code(AssistantCodeBlock)
    case table(AssistantTableBlock)
    case image(AssistantImageBlock)
    case math(AssistantMathBlock)
    case divider

    /// Stable label for DEBUG build-cost instrumentation.
    var kindName: String {
        switch self {
        case .text: return "text"
        case .list: return "list"
        case .quote: return "quote"
        case .code: return "code"
        case .table: return "table"
        case .image: return "image"
        case .math: return "math"
        case .divider: return "divider"
        }
    }

    /// Rendered UTF-16 length. The reveal cursor counts characters of the
    /// blocks that are on screen (the official controller anchors on the sum
    /// of its block lengths), not the raw Markdown source.
    ///
    /// Image and math blocks render as one atomic attachment, so they count
    /// as one character. The legacy renderer counted the alt/label text,
    /// which only changes the reveal pacing, not the visible result.
    var characterCount: Int {
        switch self {
        case .text(let text):
            return text.attributed.length
        case .list(let list):
            return list.items.reduce(0) { total, item in
                total + item.blocks.reduce(0) { $0 + $1.characterCount }
            }
        case .quote(let quote):
            return quote.blocks.reduce(0) { $0 + $1.characterCount }
        case .code(let code):
            return code.code.length
        case .table(let table):
            return table.rows.reduce(0) { total, row in
                total + row.reduce(0) { $0 + $1.length }
            }
        case .image, .math, .divider:
            return 1
        }
    }
}

/// One Markdown image that occupies its own paragraph. The reserved box is
/// the legacy attachment's footprint (`ChatMarkdownImageAttachment`), resolved
/// against the column the same way Textual does, so measurement never waits
/// for the network.
struct AssistantImageBlock {
    let url: URL
    let description: String
    let isFileReference: Bool

    func reservedSize(columnWidth: CGFloat) -> CGSize {
        let width = min(420, max(0, columnWidth))
        // `[pp]` the legacy attachment reserves a 4:3 box for remote images
        // and a 68pt chip for a session file reference.
        return CGSize(width: width, height: isFileReference ? 68 : width * 0.75)
    }
}

/// One block-level formula (`$$…$$`). Inline formulas stay attachments inside
/// a text block; a display formula gets its own centered block the way
/// Textual's `MathBlock` does.
struct AssistantMathBlock {
    let latex: String
    /// The surrounding body size; the bridge applies Textual's 1.2 scale.
    let fontSize: CGFloat

    func metrics(columnWidth: CGFloat) -> TextualMath.Metrics {
        TextualMath.metrics(latex: latex, isBlock: true,
                            fontSize: fontSize, proposalWidth: columnWidth)
    }
}

struct AssistantListBlock {
    enum Marker {
        case bullet
        case ordered(Int)
    }

    struct Item {
        let marker: Marker
        /// A list item may hold more than one block (for example a paragraph
        /// followed by a nested list); the marker aligns with the first one and
        /// the rest sit inside the item's text column.
        let blocks: [AssistantMarkdownBlock]
    }

    let items: [Item]
    /// Content leading for a bullet item: marker centre + half bullet + gap.
    let indent: CGFloat
    let markerGap: CGFloat
    let bulletSize: CGFloat
    let bulletCenterX: CGFloat
    let itemSpacing: CGFloat
    let innerSpacing: CGFloat
    let bodySize: CGFloat
    let markerColor: UIColor

    /// The product's decimal marker is a trailing-aligned label with a minimum
    /// one-em width, so its column is wider than a bullet's. Measurement and
    /// rendering both go through this method.
    func contentIndent(for marker: Marker) -> CGFloat {
        switch marker {
        case .bullet:
            return indent
        case .ordered(let ordinal):
            return orderedMarkerWidth(ordinal) + markerGap
        }
    }

    func orderedMarkerWidth(_ ordinal: Int) -> CGFloat {
        let font = UIFont.monospacedDigitSystemFont(ofSize: bodySize, weight: .regular)
        let width = ("\(ordinal)." as NSString).size(withAttributes: [.font: font]).width
        return max(bodySize, ceil(width))
    }
}

struct AssistantQuoteBlock {
    let blocks: [AssistantMarkdownBlock]
    /// Leading inset from the quote edge to its content; the rule occupies the
    /// first `barWidth` points of it.
    let inset: CGFloat
    let barWidth: CGFloat
    let innerSpacing: CGFloat
    var barColor: UIColor? = nil
}

/// A footer hosted under the TextKit body at a fixed height.
///
/// The height excludes the spacing between the reply and the footer (the
/// cell installs `AssistantFooterMetrics.groupSpacing` itself). It comes from
/// legacy view constants, never from a fitting pass, so a slow or pending
/// footer can never collapse or grow the row after layout.
struct AssistantFooterHost {
    let height: CGFloat
    let view: AnyView
}

/// The copy/like/retry footer of a finished turn, reduced to the data the
/// TextKit cell needs. The view is the product's own `SessionTurnActionsRow`,
/// hosted at a fixed height so the footer never participates in fitting.
struct AssistantTurnFooter {
    let copyText: String
    let timestampText: String

    /// The group stack puts a 4pt VStack gap between the reply and its footer;
    /// the action row itself is fixed by `SessionTurnActionsRow`.
    static let topSpacing: CGFloat = 4
    static var height: CGFloat { topSpacing + SessionTurnActionsRow.rowHeight }
}

/// A fenced code block. The code is laid out without wrapping inside a
/// horizontal scroll, so its height does not depend on the column width; the
/// card's header and padding are design constants from `ChatMarkdownCodeBlock`.
struct AssistantCodeBlock {
    let code: NSAttributedString
    let language: String?
    let headerHeight: CGFloat
    let contentPadding: CGFloat
    let cornerRadius: CGFloat
    /// Optional card chrome. `nil` keeps the Chat palette; the Code leaf
    /// supplies the official card values.
    var fillColor: UIColor? = nil
    var borderColor: UIColor? = nil
    var titleColor: UIColor? = nil
    var titleFontSize: CGFloat = 12
    var titleWeight: UIFont.Weight = .medium
    /// `nil` keeps Chat's system monospaced title. The Code page passes the
    /// official `JetBrainsMono-Regular` face; `titleWeightValue` is the CT
    /// variation weight (400), because `UIFont.Weight.regular.rawValue` is 0,
    /// not the 400 the variable-font axis expects.
    var titleFontName: String? = nil
    var titleWeightValue: CGFloat = 400
}

/// Font faces for the Markdown document. `nil` names keep the system fonts
/// (Chat); the Code page passes the official variable-font PostScript names.
struct MarkdownFontStyle {
    var bodyName: String? = nil
    var bodyItalicName: String? = nil
    var headingName: String? = nil
    var headingItalicName: String? = nil
    var monoName: String? = nil
    var bodyWeight: CGFloat = 400
    /// The Chat path keeps its semibold emphasis; the Code page overrides
    /// these with the official preset weights (bold 550, heading 550 —
    /// `EVIDENCE/round19/typography-inline.md` §1.2/§8).
    var boldWeight: CGFloat = 600
    var headingWeight: CGFloat = 600

    static let system = MarkdownFontStyle()
}

/// The official Code page's inline-code chip. The values travel as attributes
/// on the attributed string, so the drawing path never looks at a global.
///
/// Evidence: `EVIDENCE/round19/typography-inline.md` §3 — radius 6.4,
/// horizontal padding 4/side, light fill grey 0.043 @5% / dark white @7.5%,
/// light stroke (0.118,0.118,0.114) @15% / dark (0.882,0.878,0.851) @15%,
/// stroke 1/displayScale. The vertical padding has no official constant
/// (§3, §10 UNKNOWN): the chip uses the font's typographic bounds, i.e. a
/// symmetric 0 pt inset.
struct AssistantInlineCodeChipStyle {
    var cornerRadius: CGFloat
    var horizontalPadding: CGFloat
    var verticalPadding: CGFloat = 0
    var fillColor: UIColor
    var strokeColor: UIColor
}

/// The code card's chrome. Defaults are the Chat card; the Code page passes
/// the official values (44 pt header, 24 pt radius, white/#20201F fill).
struct AssistantCodeCardStyle {
    var headerHeight: CGFloat = 36
    var contentPadding: CGFloat = 14
    var cornerRadius: CGFloat = ChatMetrics.codeRadius
    var fillColor: UIColor? = nil
    var borderColor: UIColor? = nil
    var titleColor: UIColor? = nil
    var titleFontSize: CGFloat = 12
    var titleWeight: UIFont.Weight = .medium
    /// CT variation weight for the title when `fonts.monoName` is bundled.
    /// Official `codeCard.title.typography.weight` is 400 (EVIDENCE,
    /// `code-title-r10` §1).
    var titleWeightValue: CGFloat = 400
    var textColor: UIColor? = nil
    /// The running-text faces. `fonts` travels with the same style object the
    /// parser already threads, so the measurer and the renderer share them.
    var fonts: MarkdownFontStyle = .system
    /// The quote rule's width and colour. The Chat theme draws 2.5 pt; the
    /// official Code page draws 2 pt in the text ink at 0.15 alpha.
    var quoteBarWidth: CGFloat = 2.5
    var quoteBarColor: UIColor? = nil
    /// The official Code Markdown block gap (16 pt). `nil` keeps AA's Chat
    /// collapsed margins and 12 pt snapshot boundary.
    var markdownBlockSpacing: CGFloat? = nil
    /// Official inline-code chip. `nil` keeps Chat inline code as coloured
    /// mono text with no chip.
    var inlineCodeChip: AssistantInlineCodeChipStyle? = nil
    /// Official table metrics: 12 pt horizontal / 8 pt vertical padding,
    /// header fill and border/row-line colours
    /// (`EVIDENCE/round19/typography-inline.md` §5). `nil` keeps the Chat
    /// table values.
    var tableCellPaddingHorizontal: CGFloat? = nil
    var tableCellPaddingVertical: CGFloat? = nil
    var tableHeaderFillColor: UIColor? = nil
    var tableBorderColor: UIColor? = nil

    static let chat = AssistantCodeCardStyle()
}

/// A table with precomputed column widths and row heights. Both the view and
/// the measurement read these numbers, so a wrapped cell cannot make the card
/// and the stored row height disagree.
struct AssistantTableBlock {
    let rows: [[NSAttributedString]]
    let columnWidths: [CGFloat]
    let rowHeights: [CGFloat]
    let cellPaddingHorizontal: CGFloat
    let cellPaddingVertical: CGFloat
    let cornerRadius: CGFloat
    /// `nil` keeps the Chat table colours. The Code page passes the official
    /// header fill (white / #1A1A19) and border ink (grey 0.043 @10% / white
    /// @10%) — `EVIDENCE/round19/typography-inline.md` §5.
    var headerFillColor: UIColor? = nil
    var borderColor: UIColor? = nil

    var totalWidth: CGFloat { columnWidths.reduce(0, +) }
    var totalHeight: CGFloat { rowHeights.reduce(0, +) }
}

/// Marks a run that the Code page renders as an inline-code chip. The value is
/// `true`; the chip geometry and dynamic colours travel with it so the drawing
/// path reads the Code document, never the Chat path.
///
/// Evidence: `EVIDENCE/round19/typography-inline.md` §3 (the official chip is
/// painted behind the run; the paragraph line height is untouched).
nonisolated extension NSAttributedString.Key {
    static let assistantInlineCodeChip =
        NSAttributedString.Key(rawValue: "com.agentsanywhere.markdown.inlineCodeChip")
    static let assistantInlineCodeChipFill =
        NSAttributedString.Key(rawValue: "com.agentsanywhere.markdown.inlineCodeChipFill")
    static let assistantInlineCodeChipStroke =
        NSAttributedString.Key(rawValue: "com.agentsanywhere.markdown.inlineCodeChipStroke")
    static let assistantInlineCodeChipCornerRadius =
        NSAttributedString.Key(rawValue: "com.agentsanywhere.markdown.inlineCodeChipCornerRadius")
    static let assistantInlineCodeChipHorizontalPadding =
        NSAttributedString.Key(rawValue: "com.agentsanywhere.markdown.inlineCodeChipHorizontalPadding")
    static let assistantInlineCodeChipVerticalPadding =
        NSAttributedString.Key(rawValue: "com.agentsanywhere.markdown.inlineCodeChipVerticalPadding")
}

/// Official superscript / subscript style. The value is the baseline
/// coefficient: `+0.35` for superscript, `−0.15` for subscript; the run's font
/// is rebuilt at 0.75× (`EVIDENCE/round19/typography-inline.md` §8,
/// `0x101703f80` / `0x1043a4a90`).
///
/// UNKNOWN: this target's Markdown parser emits no sup/sub signal — Apple's
/// `InlinePresentationIntent` has no such case and no other attribute carries
/// one — so no current source produces this key. It is applied whenever a
/// producer tags a run, which keeps the official rule in one place instead of
/// guessing a Markdown syntax.
nonisolated enum AssistantBaselineShiftAttribute: AttributedStringKey {
    typealias Value = Double
    static let name = "com.agentsanywhere.markdown.baselineShift"
}

/// Builds the document from the same parse pipeline the product's Textual
/// renderer uses (`AttributedStringMarkdownParser` + Git/file enrichment +
/// `MarkdownBlockSnapshot.split`), then converts the block tree into UIKit
/// attributes. Conversion returns nil for any construct M3 does not render.
@MainActor
enum AssistantMarkdownDocumentParser {
    /// One parsed snapshot converted to renderable blocks. The snapshot id is
    /// the identity the streaming parser assigns; the digest changes only when
    /// the snapshot's content changes.
    struct ConvertedSnapshot {
        let id: Int
        let digest: Int
        let blocks: [AssistantMarkdownBlock]
    }

    static func convert(snapshot: MarkdownBlockSnapshot,
                        typography: TimelineTypographySnapshot,
                        codeStyle: AssistantCodeCardStyle = .chat) -> ConvertedSnapshot? {
        guard let parsed = parseTree(from: snapshot.content,
                                     parent: nil,
                                     foreground: .label,
                                     typography: typography,
                                     codeStyle: codeStyle) else {
            return nil
        }
        return ConvertedSnapshot(id: snapshot.id, digest: snapshot.digest,
                                 blocks: parsed)
    }

    static func make(text: String,
                     resolvesFileReferences: Bool,
                     typography: TimelineTypographySnapshot,
                     codeStyle: AssistantCodeCardStyle = .chat) -> AssistantMarkdownDocument? {
        guard !text.isEmpty,
              let snapshots = try? parseBlocks(text: text,
                                               resolvesFileReferences: resolvesFileReferences),
              !snapshots.isEmpty else { return nil }
        var parsedBlocks: [AssistantMarkdownBlock] = []
        var blockGroups: [Int] = []
        var blockKeys: [String] = []
        var blockDigests: [Int] = []
        for snapshot in snapshots {
            guard let converted = convert(snapshot: snapshot, typography: typography,
                                          codeStyle: codeStyle) else {
                return nil
            }
            // An empty snapshot (a stray separator) contributes nothing; it is
            // not an unsupported construct.
            parsedBlocks.append(contentsOf: converted.blocks)
            blockGroups.append(contentsOf:
                repeatElement(converted.id, count: converted.blocks.count))
            for index in converted.blocks.indices {
                blockKeys.append("\(converted.id):\(index)")
                blockDigests.append(converted.digest)
            }
        }
        return AssistantMarkdownDocument(
            blocks: parsedBlocks, blockGroups: blockGroups,
            plainTextLength: text.count,
            blockSpacing: codeStyle.markdownBlockSpacing,
            codeRoles: typography.codeMarkdownRoles,
            blockKeys: blockKeys,
            blockDigests: blockDigests)
    }

    /// The exact pipeline `ChatMarkdownView` runs for a complete document.
    /// Kept here so the TextKit path and the Textual path cannot drift.
    nonisolated static func parseBlocks(text: String,
                                        resolvesFileReferences: Bool) throws -> [MarkdownBlockSnapshot] {
        var document = try AttributedStringMarkdownParser.parse(text, syntaxExtensions: [.math])
        if resolvesFileReferences {
            for run in document.runs {
                guard run.link == nil, run.inlinePresentationIntent?.contains(.code) == true else { continue }
                let literal = String(document[run.range].characters)
                // A URL first; the file-reference matcher would otherwise
                // claim it as a path. Mirrors `ChatMarkdownView.parse`.
                if let url = ChatInlineURL.url(for: literal) {
                    document[run.range].link = url
                    continue
                }
                if let reference = SessionFileReference.inlineReference(literal) {
                    document[run.range].link = reference.link
                }
            }
        }
        document = GitDirectiveParser.enrich(document) { directives, attributes in
            var badge = AttributedString(directives.map(\.label).joined(separator: " · "),
                                         attributes: attributes)
            // `AnyAttachment` erases its wrapped value; carry the directives
            // beside it so the TextKit converter can rebuild the same badge.
            badge[GitBadgeDirectivesAttribute.self] = directives
            badge.textual.attachment = AnyAttachment(ChatGitBadgeAttachment(directives: directives))
            return badge
        }
        return MarkdownBlockSnapshot.split(document, startingAt: 0)
    }

    // MARK: - Block tree

    private struct BlockGroup {
        let intent: PresentationIntent.IntentType?
        let content: AttributedString
    }

    /// Presentation intents are ordered innermost-first. With a parent intent,
    /// a run's direct child is the component immediately before the parent; at
    /// the top level it is the outermost component. This is the same walk
    /// Textual's `BlockContent` performs.
    private static func childIntent(of intent: PresentationIntent?,
                                    parent: PresentationIntent.IntentType?)
        -> PresentationIntent.IntentType? {
        guard let intent else { return nil }
        guard let parent else { return intent.components.last }
        guard let index = intent.components.firstIndex(of: parent),
              index != intent.components.startIndex else { return nil }
        return intent.components[intent.components.index(before: index)]
    }

    private static func blockGroups(in content: AttributedString,
                                    parent: PresentationIntent.IntentType?) -> [BlockGroup] {
        var groups: [BlockGroup] = []
        var currentIntent: PresentationIntent.IntentType?
        var current = AttributedString()
        var hasCurrent = false

        func flush() {
            guard hasCurrent, !current.characters.isEmpty else { return }
            guard !current.characters.allSatisfy({ $0.isWhitespace }) else { return }
            groups.append(BlockGroup(intent: currentIntent, content: current))
        }

        for run in content.runs {
            let intent = childIntent(of: run.presentationIntent, parent: parent)
            if hasCurrent, currentIntent == intent {
                current += AttributedString(content[run.range])
            } else {
                flush()
                current = AttributedString(content[run.range])
                currentIntent = intent
                hasCurrent = true
            }
        }
        flush()
        return groups
    }

    private static func parseTree(from content: AttributedString,
                                  parent: PresentationIntent.IntentType?,
                                  foreground: UIColor,
                                  typography: TimelineTypographySnapshot,
                                  codeStyle: AssistantCodeCardStyle) -> [AssistantMarkdownBlock]? {
        guard !content.characters.isEmpty else { return [] }
        var blocks: [AssistantMarkdownBlock] = []
        for group in blockGroups(in: content, parent: parent) {
            guard let block = makeBlock(group.content,
                                        intent: group.intent,
                                        foreground: foreground,
                                        typography: typography,
                                        codeStyle: codeStyle) else {
                return nil
            }
            blocks.append(block)
        }
        return blocks
    }

    private static func makeBlock(_ content: AttributedString,
                                  intent: PresentationIntent.IntentType?,
                                  foreground: UIColor,
                                  typography: TimelineTypographySnapshot,
                                  codeStyle: AssistantCodeCardStyle) -> AssistantMarkdownBlock? {
        guard !content.characters.isEmpty else { return nil }
        guard let intent else {
            if let image = standaloneImageBlock(content) {
                return .image(image)
            }
            if let math = standaloneMathBlock(content, typography: typography) {
                return .math(math)
            }
            return textBlock(content, headingLevel: nil,
                             foreground: foreground, typography: typography,
                             codeStyle: codeStyle)
                .map(AssistantMarkdownBlock.text)
        }
        switch intent.kind {
        case .paragraph:
            if let image = standaloneImageBlock(content) {
                return .image(image)
            }
            if let math = standaloneMathBlock(content, typography: typography) {
                return .math(math)
            }
            return textBlock(content, headingLevel: nil,
                             foreground: foreground, typography: typography,
                             codeStyle: codeStyle)
                .map(AssistantMarkdownBlock.text)
        case .header(let level):
            return textBlock(content, headingLevel: level,
                             foreground: foreground, typography: typography,
                             codeStyle: codeStyle)
                .map(AssistantMarkdownBlock.text)
        case .orderedList, .unorderedList:
            return listBlock(content, listIntent: intent,
                             foreground: foreground, typography: typography,
                             codeStyle: codeStyle)
        case .blockQuote:
            return quoteBlock(content, quoteIntent: intent, typography: typography,
                              codeStyle: codeStyle)
        case .codeBlock(let languageHint):
            return codeBlock(content, language: languageHint, typography: typography,
                             codeStyle: codeStyle)
        case .thematicBreak:
            // Textual's default thematic break: a hairline divider with
            // 1.6em spacing on both sides (`DividerThematicBreakStyle`).
            return .divider
        case .table(let columns):
            return tableBlock(content, tableIntent: intent, columns: columns,
                              foreground: foreground, typography: typography,
                              codeStyle: codeStyle)
        default:
            // Thematic breaks, block HTML and mixed attachment runs are still
            // hosting-only. One unsupported block makes the whole row fall
            // back, never a half-TextKit reply.
            return nil
        }
    }

    /// A paragraph whose only visible content is one Markdown image. A mixed
    /// text+image paragraph still returns nil: the legacy renderer keeps the
    /// inline flow, and "宁缺勿假" forbids a half-rendered reply.
    private static func standaloneImageBlock(
        _ content: AttributedString
    ) -> AssistantImageBlock? {
        var found: (url: URL, description: String)?
        for run in content.runs {
            if let url = run.imageURL {
                guard found == nil else { return nil }
                found = (url, String(content[run.range].characters))
                continue
            }
            if run.textual.attachment != nil { return nil }
            if String(content[run.range].characters).contains(where: { !$0.isWhitespace }) {
                return nil
            }
        }
        guard let found else { return nil }
        return AssistantImageBlock(
            url: found.url,
            description: found.description,
            isFileReference: SessionFileReference.path(from: found.url) != nil)
    }

    /// A paragraph whose only visible content is one display-style formula.
    /// Inline formulas stay attachments inside a text block.
    private static func standaloneMathBlock(
        _ content: AttributedString,
        typography: TimelineTypographySnapshot
    ) -> AssistantMathBlock? {
        var descriptor: TextualMath.Descriptor?
        for run in content.runs {
            if let attachment = run.textual.attachment {
                guard descriptor == nil,
                      let math = TextualMath.descriptor(for: attachment) else { return nil }
                descriptor = math
                continue
            }
            if run.imageURL != nil { return nil }
            if String(content[run.range].characters).contains(where: { !$0.isWhitespace }) {
                return nil
            }
        }
        guard let descriptor, descriptor.isBlock else { return nil }
        return AssistantMathBlock(latex: descriptor.latex, fontSize: typography.body)
    }

    private static func listBlock(_ content: AttributedString,
                                  listIntent: PresentationIntent.IntentType,
                                  foreground: UIColor,
                                  typography: TimelineTypographySnapshot,
                                  codeStyle: AssistantCodeCardStyle) -> AssistantMarkdownBlock? {
        let groups = blockGroups(in: content, parent: listIntent)
        guard !groups.isEmpty else { return nil }
        var items: [AssistantListBlock.Item] = []
        items.reserveCapacity(groups.count)
        for group in groups {
            guard let intent = group.intent,
                  case .listItem(let ordinal) = intent.kind,
                  let children = parseTree(from: group.content,
                                           parent: intent,
                                           foreground: foreground,
                                           typography: typography,
                                           codeStyle: codeStyle),
                  !children.isEmpty else {
                return nil
            }
            let marker: AssistantListBlock.Marker
            if case .orderedList = listIntent.kind {
                marker = .ordered(ordinal)
            } else {
                marker = .bullet
            }
            items.append(AssistantListBlock.Item(marker: marker, blocks: children))
        }
        guard !items.isEmpty else { return nil }

        let scale = typography.body / ChatMetrics.referenceBodySize
        if let roles = typography.codeMarkdownRoles {
            // [E] typography-inline.md §6 — `indentSize = 24.0` per level
            // (Code theme `0x10170a99c`), item pitch = the paragraph-after
            // 17 pt (`fontSize × 1.0`). The recursive item tree already adds
            // one 24 pt indent per nesting level; the bullet glyph/ordered
            // digit itself is UNKNOWN (§10 #1/#2), so the existing AA marker
            // geometry stays.
            let bulletSize = ChatMetrics.bulletSize * scale
            let bulletCenterX = ChatMetrics.bulletCenterX * scale
            return .list(AssistantListBlock(
                items: items,
                indent: roles.listIndent,
                markerGap: max(0, roles.listIndent - (bulletCenterX + bulletSize / 2)),
                bulletSize: bulletSize,
                bulletCenterX: bulletCenterX,
                itemSpacing: roles.listSpacing,
                innerSpacing: roles.listSpacing,
                bodySize: typography.body,
                markerColor: foreground))
        }
        return .list(AssistantListBlock(
            items: items,
            indent: ChatMetrics.listTextIndent * scale,
            markerGap: ChatMetrics.listMarkerGap * scale,
            bulletSize: ChatMetrics.bulletSize * scale,
            bulletCenterX: ChatMetrics.bulletCenterX * scale,
            // Textual replaces block spacing inside a list with the list item
            // pitch: body line spacing + the 2pt extra gap.
            itemSpacing: ChatMetrics.listItemSpacing * scale,
            innerSpacing: typography.paragraphSpacing * scale,
            bodySize: typography.body,
            markerColor: foreground))
    }

    private static func quoteBlock(_ content: AttributedString,
                                   quoteIntent: PresentationIntent.IntentType,
                                   typography: TimelineTypographySnapshot,
                                   codeStyle: AssistantCodeCardStyle) -> AssistantMarkdownBlock? {
        // The product draws quote text in the body-template ink, not primary.
        guard let children = parseTree(from: content,
                                       parent: quoteIntent,
                                       foreground: ChatTextUIColors.bodyTemplate,
                                       typography: typography,
                                       codeStyle: codeStyle),
              !children.isEmpty else { return nil }
        let scale = typography.body / ChatMetrics.referenceBodySize
        return .quote(AssistantQuoteBlock(
            blocks: children,
            // `ChatBlockQuoteStyle` pads by `ChatMetrics.scaled(12)`.
            inset: 12 * scale,
            barWidth: codeStyle.quoteBarWidth,
            // The Code page already resolved the paragraph-after role
            // (body size × 1.0); Chat keeps its ratio-times-body conversion.
            innerSpacing: typography.codeMarkdownRoles?.listSpacing
                ?? typography.paragraphSpacing * scale,
            barColor: codeStyle.quoteBarColor))
    }

    private static func codeBlock(_ content: AttributedString,
                                  language: String?,
                                  typography: TimelineTypographySnapshot,
                                  codeStyle: AssistantCodeCardStyle) -> AssistantMarkdownBlock? {
        // A fence's characters are the code, even if a syntax extension left
        // an attachment marker on a run (math inside a code fence is kept as
        // source). Never reject the whole document for it.
        var code = String(content.characters)
        // The block parser leaves the separator newline at the end; keeping it
        // would add an empty code line to the measured card.
        while code.hasSuffix("\n") || code.hasSuffix("\r") { code.removeLast() }

        let size = typography.codeBlockPin ?? typography.body * typography.codeBlockRatio
        let lineSpacing = max(0, size * typography.codeBlockLineSpacingRatio)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.paragraphSpacing = 0
        // Code keeps its character order even inside an RTL reply.
        paragraph.baseWritingDirection = .leftToRight
        let attributed = NSAttributedString(
            string: code,
            attributes: [
                .font: MarkdownFontFactory.font(
                    name: codeStyle.fonts.monoName, size: size,
                    weight: codeStyle.fonts.bodyWeight),
                .foregroundColor: codeStyle.textColor ?? ChatTextUIColors.text,
                .paragraphStyle: paragraph,
            ])
        // The Chat card is the default style (36 pt header, 14 pt padding,
        // `ChatMetrics.codeRadius`); the Code page supplies the official
        // chrome through `AssistantCodeCardStyle`.
        return .code(AssistantCodeBlock(
            code: attributed,
            language: language,
            headerHeight: codeStyle.headerHeight,
            contentPadding: codeStyle.contentPadding,
            cornerRadius: codeStyle.cornerRadius,
            fillColor: codeStyle.fillColor,
            borderColor: codeStyle.borderColor,
            titleColor: codeStyle.titleColor,
            titleFontSize: codeStyle.titleFontSize,
            titleWeight: codeStyle.titleWeight,
            titleFontName: codeStyle.fonts.monoName,
            titleWeightValue: codeStyle.titleWeightValue))
    }

    private static func tableBlock(_ content: AttributedString,
                                   tableIntent: PresentationIntent.IntentType,
                                   columns: [PresentationIntent.TableColumn],
                                   foreground: UIColor,
                                   typography: TimelineTypographySnapshot,
                                   codeStyle: AssistantCodeCardStyle) -> AssistantMarkdownBlock? {
        let rowGroups = blockGroups(in: content, parent: tableIntent)
        guard !rowGroups.isEmpty else { return nil }

        var rawRows: [[(column: Int, content: AttributedString)]] = []
        for rowGroup in rowGroups {
            guard let rowIntent = rowGroup.intent else { return nil }
            switch rowIntent.kind {
            case .tableHeaderRow, .tableRow:
                break
            default:
                return nil
            }
            var cells: [(column: Int, content: AttributedString)] = []
            var nextColumn = 0
            for cellGroup in blockGroups(in: rowGroup.content, parent: rowIntent) {
                let column: Int
                if let cellIntent = cellGroup.intent,
                   case .tableCell(let columnIndex) = cellIntent.kind {
                    column = columnIndex
                } else {
                    column = nextColumn
                }
                cells.append((column: column, content: cellGroup.content))
                nextColumn = column + 1
            }
            rawRows.append(cells)
        }

        let widestRow = rawRows.map { row in
            (row.map { $0.column }.max() ?? -1) + 1
        }.max() ?? 0
        let columnCount = max(1, max(columns.count, widestRow))

        var rows: [[NSAttributedString]] = []
        rows.reserveCapacity(rawRows.count)
        for (rowIndex, rawRow) in rawRows.enumerated() {
            var cells = Array(repeating: NSAttributedString(), count: columnCount)
            for cell in rawRow where cell.column >= 0 && cell.column < columnCount {
                guard let attributed = tableCell(
                    cell.content,
                    isHeader: rowIndex == 0,
                    column: cell.column,
                    columns: columns,
                    foreground: foreground,
                    typography: typography,
                    codeStyle: codeStyle) else { return nil }
                cells[cell.column] = attributed
            }
            rows.append(cells)
        }

        // [E] typography-inline.md §5 — the Code page's cell padding is
        // 12 pt horizontal / 8 pt vertical (`0x1042cba20` / `0x1042cba18`);
        // Chat keeps its own values.
        let paddingHorizontal = codeStyle.tableCellPaddingHorizontal
            ?? ChatMetrics.tableCellPadHorizontal
        let paddingVertical = codeStyle.tableCellPaddingVertical
            ?? ChatMetrics.tableCellPadVertical
        // Column widths and row heights depend only on the cell text, not on
        // the timeline's column width: the table scrolls sideways.
        let metrics = AssistantMarkdownTextLayout.tableMetrics(
            rows: rows,
            paddingHorizontal: paddingHorizontal,
            paddingVertical: paddingVertical)
        return .table(AssistantTableBlock(
            rows: rows,
            columnWidths: metrics.widths,
            rowHeights: metrics.heights,
            cellPaddingHorizontal: paddingHorizontal,
            cellPaddingVertical: paddingVertical,
            cornerRadius: ChatMetrics.tableRadius,
            headerFillColor: codeStyle.tableHeaderFillColor,
            borderColor: codeStyle.tableBorderColor))
    }

    private static func tableCell(_ content: AttributedString,
                                  isHeader: Bool,
                                  column: Int,
                                  columns: [PresentationIntent.TableColumn],
                                  foreground: UIColor,
                                  typography: TimelineTypographySnapshot,
                                  codeStyle: AssistantCodeCardStyle) -> NSAttributedString? {
        let roles = typography.codeMarkdownRoles
        let font: UIFont
        if roles != nil {
            // [E] typography-inline.md §5 — the cell uses the body renderer:
            // 17 pt / 400 (resolved by the snapshot), header included. The
            // official draw pass writes only the header background; no font
            // override exists (INFERENCE for "not bold", §5/§10 #5).
            font = MarkdownFontFactory.font(
                name: codeStyle.fonts.bodyName,
                size: typography.body,
                weight: codeStyle.fonts.bodyWeight)
        } else {
            font = UIFont.systemFont(ofSize: ChatMetrics.tableCellSize,
                                     weight: isHeader ? .semibold : .regular)
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = roles.map { max(0, $0.bodyLineSpacing) } ?? 0
        paragraph.paragraphSpacing = 0
        paragraph.firstLineHeadIndent = 0
        paragraph.alignment = tableAlignment(column: column, columns: columns)
        paragraph.baseWritingDirection = typography.layoutDirection == 1
            ? .rightToLeft : .leftToRight
        guard let attributed = inlineAttributedString(
            content, baseFont: font, baseColor: foreground,
            paragraph: paragraph, typography: typography,
            fonts: codeStyle.fonts,
            baseFamily: codeStyle.fonts.bodyName,
            italicFamily: codeStyle.fonts.bodyItalicName,
            baseWeight: codeStyle.fonts.bodyWeight,
            chipStyle: codeStyle.inlineCodeChip) else { return nil }
        trimBoundaryWhitespace(attributed)
        // Table cells do not expose link interaction. The attribute is dropped
        // at conversion time so a file reference keeps the converter's ink
        // (pp 2026-11-18: 表格里两个蓝，亮一点的蓝色不对). The cell is a
        // selectable text view now, so restoring links later is a matter of
        // removing this strip, not of rewriting the table.
        if attributed.length > 0 {
            attributed.removeAttribute(.link,
                range: NSRange(location: 0, length: attributed.length))
        }
        return attributed
    }

    private static func tableAlignment(column: Int,
                                       columns: [PresentationIntent.TableColumn]) -> NSTextAlignment {
        guard columns.indices.contains(column) else { return .natural }
        switch columns[column].alignment {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        @unknown default: return .natural
        }
    }

    // MARK: - Text conversion

    private static func textBlock(_ content: AttributedString,
                                  headingLevel: Int?,
                                  foreground: UIColor,
                                  typography: TimelineTypographySnapshot,
                                  codeStyle: AssistantCodeCardStyle) -> AssistantTextBlock? {
        guard !content.characters.isEmpty else { return nil }

        let fonts = codeStyle.fonts
        let isHeading = headingLevel != nil
        let roles = typography.codeMarkdownRoles
        let bodySize = typography.body
        let headingSize = headingLevel.map { level -> CGFloat in
            if let roles, roles.headingSize(for: level) > 0 {
                return roles.headingSize(for: level)
            }
            guard !typography.headings.isEmpty else { return bodySize }
            let index = min(max(level - 1, 0), typography.headings.count - 1)
            return typography.headings[index]
        }
        let baseSize = headingSize ?? bodySize
        let baseWeight = isHeading
            ? fonts.headingWeight
            : (typography.boldText ? fonts.boldWeight : fonts.bodyWeight)
        let baseFamily = isHeading
            ? (fonts.headingName ?? fonts.bodyName)
            : fonts.bodyName
        let italicFamily = isHeading
            ? (fonts.headingItalicName ?? fonts.headingName
                ?? fonts.bodyItalicName ?? fonts.bodyName)
            : (fonts.bodyItalicName ?? fonts.bodyName)
        let baseFont = MarkdownFontFactory.font(
            name: baseFamily, size: baseSize, weight: baseWeight)
        // [E] typography-inline.md §2/§7 — the official attributed path calls
        // `setMinimumLineHeight(resolvedLineHeight)` (27.2 / 31.2 / 26),
        // scaled with the role's text style. AA keeps its existing
        // lineSpacing shape (`lineHeight − the face's real natural line
        // height`, clamped at 0, which is the same "minimum" semantics) so
        // every line in the block shares one line box.
        let lineSpacing: CGFloat
        if let roles {
            if let headingLevel {
                lineSpacing = max(0, roles.headingLineHeight(for: headingLevel)
                                     - baseFont.lineHeight)
            } else {
                lineSpacing = max(0, roles.bodyLineSpacing)
            }
        } else {
            lineSpacing = headingLevel == nil
                ? typography.lineSpacing / ChatMetrics.referenceBodySize * bodySize
                : 0
        }

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = max(0, lineSpacing)
        // [E] typography-inline.md §2 — paragraph-after is
        // `fontSize × 1.0 = 17 pt` (`CodePageTheme.markdownParagraphSpacing`,
        // unchanged). AA's block model makes one text view per paragraph, so
        // the visible gap between paragraphs is the Code document's 16 pt
        // block spacing; the 17 pt role is carried by
        // `CodePageMarkdownRoles.listSpacing` for list/quote pitch and by the
        // estimate path. It is not added again inside the block.
        paragraph.paragraphSpacing = 0
        // [E] typography-inline.md §2 — `setFirstLineHeadIndent: 0`.
        paragraph.firstLineHeadIndent = 0
        paragraph.baseWritingDirection = typography.layoutDirection == 1
            ? .rightToLeft : .leftToRight

        guard let output = inlineAttributedString(
            content, baseFont: baseFont, baseColor: foreground,
            paragraph: paragraph, typography: typography, fonts: fonts,
            baseFamily: baseFamily, italicFamily: italicFamily,
            baseWeight: baseWeight, chipStyle: codeStyle.inlineCodeChip)
        else { return nil }
        trimBoundaryWhitespace(output)
        return output.length > 0
            ? AssistantTextBlock(attributed: output, headingLevel: headingLevel)
            : nil
    }

    /// Shared inline conversion for running text and table cells. On the Chat
    /// path `baseFont` carries the block's own size, so inline code scales
    /// from it the way Textual's `.fontScale` does. On the Code page the
    /// official `monospaced` preset is an absolute 15 pt role, so inline code
    /// keeps its own size inside headings and table cells too.
    private static func inlineAttributedString(_ content: AttributedString,
                                               baseFont: UIFont,
                                               baseColor: UIColor,
                                               paragraph: NSParagraphStyle,
                                               typography: TimelineTypographySnapshot,
                                               fonts: MarkdownFontStyle = .system,
                                               baseFamily: String? = nil,
                                               italicFamily: String? = nil,
                                               baseWeight: CGFloat = 400,
                                               chipStyle: AssistantInlineCodeChipStyle? = nil)
        -> NSMutableAttributedString? {
        let roles = typography.codeMarkdownRoles
        // [E] typography-inline.md §3 — the Code page's inline code is the
        // `monospaced` preset (15 pt, `.footnote`), an absolute pin that does
        // not shrink or grow with the surrounding role (a heading or a table
        // cell still shows 15 pt mono). Chat keeps its ratio-of-the-base
        // behaviour.
        let inlineCodeSize: CGFloat
        if let roles {
            inlineCodeSize = roles.inlineCodeSize
        } else {
            let inlineCodeRatio = typography.body > 0
                ? (typography.inlineCodePin.map { $0 / typography.body }
                    ?? typography.inlineCodeRatio)
                : typography.inlineCodeRatio
            inlineCodeSize = baseFont.pointSize * inlineCodeRatio
        }

        let output = NSMutableAttributedString()
        for run in content.runs {
            // Textual resolves images after parsing (`run.imageURL`), while
            // Git badges and math arrive as textual attachments. They are
            // inlined as TextKit attachments; rejecting the whole block here
            // used to blank the entire reply (the `---` bug class).
            if let attachment = run.textual.attachment {
                if let directives = run[GitBadgeDirectivesAttribute.self] {
                    let label = directives.map(\.label).joined(separator: " · ")
                    let metrics = AssistantInlineAttachment.gitBadgeMetrics(
                        label: label, baseFontSize: baseFont.pointSize)
                    output.append(NSAttributedString(attachment: AssistantInlineAttachment(
                        payload: .gitBadge(directives),
                        size: metrics.size,
                        baselineOffset: metrics.baselineOffset,
                        accessibilityText: label)))
                    continue
                }
                if let math = TextualMath.descriptor(for: attachment) {
                    let fontSize = baseFont.pointSize
                    let metrics = TextualMath.metrics(
                        latex: math.latex, isBlock: math.isBlock,
                        fontSize: fontSize)
                    output.append(NSAttributedString(attachment: AssistantInlineAttachment(
                        payload: .math(latex: math.latex, isBlock: math.isBlock,
                                       fontSize: fontSize),
                        size: metrics.size,
                        baselineOffset: metrics.baselineOffset,
                        accessibilityText: math.latex)))
                    continue
                }
                // Unknown attachment: keep whatever characters it carries.
            }
            if run.imageURL != nil {
                // A mixed text+image paragraph cannot host the block image
                // view. Keep the surrounding text visible; a paragraph that is
                // only an image is handled by `standaloneImageBlock`.
                continue
            }
            var text = String(content[run.range].characters)
            // Textual renders a soft break as a space (`Formatter` maps it to
            // `.text(" ")`); copying the literal newline would add a line that
            // the product never shows, especially inside list items.
            if run.inlinePresentationIntent?.contains(.softBreak) == true {
                text = " "
            }
            guard !text.isEmpty else { continue }
            var font = baseFont
            var color = baseColor
            var isCode = false
            var isBold = false
            var underline: NSUnderlineStyle?
            var strikethrough: NSUnderlineStyle?
            var baselineOffset: CGFloat?

            // Inline code that carries a link — a URL or a file reference —
            // draws as a link, not a code chip (pp 2026-11-22): every
            // tappable thing shares one look. Only link-less code keeps the
            // chip.
            let linkedCodeIsLink = run.link != nil

            if let inline = run.inlinePresentationIntent {
                if inline.contains(.code), !linkedCodeIsLink {
                    isCode = true
                    // [E] typography-inline.md §3/§8 — the official inline-code
                    // preset is weight 400. Chat keeps AA's optional bold-ink
                    // setting; the Code page follows the official preset.
                    let codeWeight = roles != nil
                        ? fonts.bodyWeight
                        : (typography.inlineCodeBold
                            ? fonts.boldWeight : fonts.bodyWeight)
                    if let mono = fonts.monoName {
                        font = MarkdownFontFactory.font(
                            name: mono, size: inlineCodeSize,
                            weight: codeWeight)
                    } else {
                        font = UIFont.monospacedSystemFont(ofSize: inlineCodeSize,
                            weight: typography.inlineCodeBold ? .semibold : .regular)
                    }
                    color = ChatTextUIColors.bodyTemplate
                }
                if inline.contains(.stronglyEmphasized) {
                    isBold = true
                    if let family = isCode ? fonts.monoName : baseFamily {
                        font = MarkdownFontFactory.font(
                            name: family, size: font.pointSize,
                            weight: fonts.boldWeight)
                    } else {
                        font = font.withWeight(.semibold)
                    }
                }
                if inline.contains(.emphasized) {
                    if isCode {
                        // No italic mono face is bundled; keep the upright mono.
                    } else if let italicFamily {
                        // [E] typography-inline.md §8 — italic 400, bold-italic
                        // 550. On the Code page the run's own weight (not the
                        // heading's 550) decides the italic face; Chat keeps
                        // its existing heading-relative weight.
                        let italicWeight = roles != nil
                            ? (isBold ? fonts.boldWeight : fonts.bodyWeight)
                            : (isBold ? fonts.boldWeight : baseWeight)
                        font = MarkdownFontFactory.font(
                            name: italicFamily, size: font.pointSize,
                            weight: italicWeight)
                    } else {
                        font = font.withItalic()
                    }
                }
                if inline.contains(.strikethrough) {
                    strikethrough = .single
                }
            }
            if let url = run.link {
                color = ChatTextUIColors.link
                // [E] typography-inline.md §4 — the official link delegate
                // returns `NSUnderlineStyle = 1` for every link; the Code page
                // follows that. Chat keeps its web-only underline. A marked
                // link chip (an app link carried by an inline-code run) is
                // drawn by the chip instead: the official delegate returns an
                // empty dictionary for it, so it gets no underline.
                if roles != nil {
                    // Every link in the Code page keeps the official
                    // underline (pp 2026-11-22); the tap destination is the
                    // only difference between a file reference and a URL.
                    if !isCode { underline = .single }
                } else if ChatLink.isWeb(url) {
                    underline = .single
                }
            }
            // [E] typography-inline.md §8 — superscript/subscript: 0.75× size,
            // baseline +0.35 / −0.15 × size. UNKNOWN: no Markdown intent in
            // this pipeline emits the attribute (see the key's declaration).
            if let shift = run.attributes[AssistantBaselineShiftAttribute.self],
               shift != 0 {
                let originalSize = font.pointSize
                font = font.withSize(originalSize * 0.75)
                baselineOffset = originalSize * CGFloat(shift)
            }

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: color,
                .paragraphStyle: paragraph,
            ]
            // The parser knows the destination, but this converter used to
            // emit only the link *styling* (colour/underline). UITextView and
            // the Code page's tap fallback both look for `.link`; without it
            // the underlined text is not interactive (595/596 symptom).
            if let url = run.link {
                attributes[.link] = url
            }
            if let underline {
                attributes[.underlineStyle] = underline.rawValue
            }
            if let strikethrough {
                attributes[.strikethroughStyle] = strikethrough.rawValue
            }
            if let baselineOffset {
                attributes[.baselineOffset] = baselineOffset
            }
            if isCode, let chipStyle {
                // The chip is painted from these values by
                // `AssistantMarkdownBlockTextView`; none of them participates
                // in TextKit layout, so render and measurement stay identical.
                attributes[.assistantInlineCodeChip] = true
                attributes[.assistantInlineCodeChipFill] = chipStyle.fillColor
                attributes[.assistantInlineCodeChipStroke] = chipStyle.strokeColor
                attributes[.assistantInlineCodeChipCornerRadius] =
                    NSNumber(value: Double(chipStyle.cornerRadius))
                attributes[.assistantInlineCodeChipHorizontalPadding] =
                    NSNumber(value: Double(chipStyle.horizontalPadding))
                attributes[.assistantInlineCodeChipVerticalPadding] =
                    NSNumber(value: Double(chipStyle.verticalPadding))
            }
            if !isCode {
                text = replacingHTMLBreaks(text)
            }
            output.append(NSAttributedString(string: text, attributes: attributes))
        }
        padInlineCodeChips(output)
        return output
    }

    /// Models sometimes write an HTML `<br>` to break a line inside a
    /// paragraph or a table cell. Textual leaves the tag as text; outside code
    /// the tag can only be markup, so draw a real line break instead
    /// (pp 2026-11-13). Code blocks and inline code never reach this path.
    private static func replacingHTMLBreaks(_ text: String) -> String {
        let characters = Array(text)
        let lowercased = Array(text.lowercased())
        guard lowercased.count == characters.count else { return text }
        var result = ""
        var index = 0
        while index < characters.count {
            if index + 3 < characters.count,
               lowercased[index] == "<",
               lowercased[index + 1] == "b",
               lowercased[index + 2] == "r" {
                var close = index + 3
                if close < characters.count, characters[close] == " " {
                    close += 1
                }
                if close < characters.count, characters[close] == "/" {
                    close += 1
                }
                if close < characters.count, characters[close] == ">" {
                    result.append("\n")
                    index = close + 1
                    continue
                }
            }
            result.append(characters[index])
            index += 1
        }
        return result
    }

    /// Adds real layout space around every inline-code chip.
    ///
    /// The chip fill only overhangs the run; the next glyph's advance still
    /// starts at the run boundary, so its ink lands inside the fill (Chinese
    /// punctuation looked swallowed by the capsule). A no-break space
    /// (U+00A0) has a real word-space advance and never breaks a line, so the
    /// neighbouring glyph physically moves away without a visible new
    /// character.
    ///
    /// A bare space is not enough, though: the fill overhangs the run by the
    /// chip's horizontal padding and a word space is only about 0.25 em wide,
    /// so at body size the padding eats all but a fraction of a point of it
    /// and the neighbouring glyph touched the capsule. Each side therefore
    /// gets the padding as extra
    /// `.kern` on top of the space, which leaves one clear word space between
    /// the fill's edge and the neighbour. Whitespace already present in the
    /// source gets the kern instead of a second character. Chip frames come
    /// from the code run alone, so the kern on a neighbour never moves or
    /// resizes the chip, and measurement sees the same attributed string.
    private static func padInlineCodeChips(_ output: NSMutableAttributedString) {
        let string = output.string as NSString
        let length = string.length
        // Merge contiguous attribute runs first: one code span can arrive as
        // several runs, and padding between them would cut the capsule into
        // pieces (minX / - / 4 each getting its own chip).
        var spans: [(start: Int, end: Int)] = []
        output.enumerateAttribute(
            .assistantInlineCodeChip,
            in: NSRange(location: 0, length: length),
            options: []) { value, range, _ in
            guard (value as? NSNumber)?.boolValue == true else { return }
            spans.append((range.location, range.location + range.length))
        }
        var merged: [(start: Int, end: Int)] = []
        for span in spans {
            if let last = merged.last, span.start <= last.end {
                merged[merged.count - 1].end = max(last.end, span.end)
            } else {
                merged.append(span)
            }
        }
        // Characters to insert (with the kern they carry) and extra kern for
        // whitespace the source already has. Both sides of a span get the
        // chip's own padding; a space shared by two chips accumulates both.
        var insertions: [(index: Int, kern: CGFloat)] = []
        var whitespaceKerns: [Int: CGFloat] = [:]
        func padding(of span: (start: Int, end: Int)) -> CGFloat {
            (output.attribute(.assistantInlineCodeChipHorizontalPadding,
                              at: span.start, effectiveRange: nil) as? NSNumber)
                .map { CGFloat($0.doubleValue) }
                ?? CodePageTheme.inlineCodeChipHorizontalPadding
        }
        func classify(_ index: Int, insertAt: Int, kern: CGFloat) {
            guard let scalar = Unicode.Scalar(string.character(at: index)) else { return }
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                insertions.append((insertAt, kern))
            } else if !CharacterSet.newlines.contains(scalar) {
                // A chip that starts or ends a line keeps the overlay's room
                // instead; only real inline whitespace carries the kern.
                whitespaceKerns[index, default: 0] += kern
            }
        }
        for span in merged {
            let kern = padding(of: span)
            if span.start > 0 { classify(span.start - 1, insertAt: span.start, kern: kern) }
            if span.end < length { classify(span.end, insertAt: span.end, kern: kern) }
        }
        // Existing characters first: insertions below shift every later index.
        for (index, kern) in whitespaceKerns {
            let existing = (output.attribute(.kern, at: index, effectiveRange: nil) as? NSNumber)
                .map { CGFloat($0.doubleValue) } ?? 0
            output.addAttribute(
                .kern, value: NSNumber(value: Double(existing + kern)),
                range: NSRange(location: index, length: 1))
        }
        guard !insertions.isEmpty else { return }
        let font = output.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
        for (index, kern) in insertions.sorted(by: { $0.index > $1.index }) {
            var attributes: [NSAttributedString.Key: Any] = [
                .kern: NSNumber(value: Double(kern)),
            ]
            if let font { attributes[.font] = font }
            output.insert(
                NSAttributedString(string: "\u{00A0}", attributes: attributes),
                at: index)
        }
    }

    /// Block boundaries already provide the spacing between structures; the
    /// parser leaves the separating newline inside each run. Keeping it would
    /// add an empty line to the block's measured height.
    private static func trimBoundaryWhitespace(_ output: NSMutableAttributedString) {
        let string = output.string as NSString
        let whitespace = CharacterSet.whitespacesAndNewlines
        var lower = 0
        var upper = string.length
        while lower < upper,
              let scalar = Unicode.Scalar(string.character(at: lower)),
              whitespace.contains(scalar) {
            lower += 1
        }
        while upper > lower,
              let scalar = Unicode.Scalar(string.character(at: upper - 1)),
              whitespace.contains(scalar) {
            upper -= 1
        }
        if upper < string.length {
            output.deleteCharacters(in: NSRange(location: upper, length: string.length - upper))
        }
        if lower > 0 {
            output.deleteCharacters(in: NSRange(location: 0, length: lower))
        }
    }
}

/// UIKit bridge for the chat inks. Textual's `Color` cannot be handed to
/// `NSAttributedString`; both views resolve the same stored pair.
enum ChatTextUIColors {
    static var bodyTemplate: UIColor { dynamic(ChatColorStore.bodyTemplate) }
    static var link: UIColor { dynamic(ChatColorStore.link) }
    static var quoteBar: UIColor { dynamic(ChatPalette.quoteBar) }
    static var text: UIColor { dynamic(ChatPalette.text) }
    static var codeCardFill: UIColor { dynamic(ChatPalette.codeCardFill) }
    static var codeCardBorder: UIColor { dynamic(ChatPalette.codeCardBorder) }
    static var codeHeaderDivider: UIColor { dynamic(ChatPalette.codeHeaderDivider) }
    static var codeHeaderLabel: UIColor { dynamic(ChatPalette.codeHeaderLabel) }
    static var codeHeaderIcon: UIColor { dynamic(ChatPalette.codeHeaderIcon) }
    static var tableLine: UIColor { dynamic(ChatPalette.tableLine) }
    static var tableHeaderFill: UIColor { dynamic(ChatPalette.tableHeaderFill) }

    // Syntax tokens, mirroring `ChatHighlighterTheme`.
    static var synKey: UIColor { dynamic(ChatPalette.synKey) }
    static var synString: UIColor { dynamic(ChatPalette.synString) }
    static var synComment: UIColor { dynamic(ChatPalette.synComment) }
    static var synPunct: UIColor { dynamic(ChatPalette.synPunct) }
    static var synKeyword: UIColor { dynamic(ChatPalette.synKeyword) }
    static var synNumber: UIColor { dynamic(ChatPalette.synNumber) }
    static var synType: UIColor { dynamic(ChatPalette.synType) }
    static var synFunction: UIColor { dynamic(ChatPalette.synFunction) }

    private static func dynamic(_ pair: ChatColorSettings.Pair) -> UIColor {
        UIColor { traits in
            let hex = traits.userInterfaceStyle == .dark ? pair.dark : pair.light
            guard let (r, g, b) = ChatColorSettings.parse(hex) else { return .label }
            return UIColor(red: CGFloat(r) / 255, green: CGFloat(g) / 255,
                           blue: CGFloat(b) / 255, alpha: 1)
        }
    }

    private static func dynamic(_ token: ChatPalette.Token) -> UIColor {
        UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? token.dark : token.light
            return UIColor(red: CGFloat((value >> 16) & 0xFF) / 255,
                           green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255,
                           alpha: 1)
        }
    }
}

private extension UIFont {
    func withSize(_ size: CGFloat) -> UIFont {
        UIFont(descriptor: fontDescriptor, size: max(1, size))
    }

    func withWeight(_ weight: UIFont.Weight) -> UIFont {
        let descriptor = fontDescriptor.addingAttributes([
            .traits: [UIFontDescriptor.TraitKey.weight: weight],
        ])
        return UIFont(descriptor: descriptor, size: pointSize)
    }

    func withItalic() -> UIFont {
        let traits = fontDescriptor.symbolicTraits.union(.traitItalic)
        guard let descriptor = fontDescriptor.withSymbolicTraits(traits) else { return self }
        return UIFont(descriptor: descriptor, size: pointSize)
    }
}

/// Identity of one rendered block inside a streaming document. The snapshot id
/// comes from `MarkdownParseState` and survives batches; `index` is the block's
/// position inside that snapshot.
nonisolated struct AssistantBlockID: Hashable {
    let snapshot: Int
    let index: Int
}

/// A streaming document plus the boundary between settled and revealing
/// content. Blocks before `stableBlockCount` never change again, so the cell
/// may keep their views; the tail is the text after the last safe split and is
/// rendered by the existing reveal view.
struct AssistantStreamingDocument {
    let document: AssistantMarkdownDocument
    /// One id per rendered block, in document order.
    let blockIDs: [AssistantBlockID]
    let stableBlockIDs: [AssistantBlockID]
    /// Blocks settled *before this batch*. A block that completed in this
    /// batch stays in the tail for one more frame, so its last glyphs still
    /// run the reveal animation instead of appearing already typeset.
    let stableBlockCount: Int
    let tailText: String
    /// Bumped when the text stops extending the previous batch (a correction or
    /// a recovery snapshot). The cell must rebuild rather than reuse views.
    let generation: Int
}

/// Builds the streaming document incrementally: completed snapshots are parsed
/// and converted once, the open tail is reparsed each batch. The work stays on
/// the main actor (the conversion needs UIKit colours); the measured cost of
/// the tail is sub-millisecond for the fixtures, so this keeps the adapter's
/// synchronous contract instead of adding async document delivery.
@MainActor
final class AssistantStreamingDocumentBuilder {
    private let codeStyle: AssistantCodeCardStyle
    private let resolvesFileReferences: Bool
    /// Ink mapping applied to each block once, when that block is converted.
    /// The Code page passes its official text colours here; Chat passes nil
    /// and keeps the parser's own attributes.
    private let colorize: ((AssistantMarkdownBlock) -> AssistantMarkdownBlock)?
    private var state = MarkdownParseState()
    private var stable: [AssistantMarkdownDocumentParser.ConvertedSnapshot] = []
    private var lastText = ""
    private var generation = 0
    private(set) var isRejected = false
    /// The render boundary from the previous batch. Blocks completed in the
    /// current batch are not promoted until the next one.
    private var promotedSnapshotCount = 0
    private var promotedPrefixText = ""

    init(codeStyle: AssistantCodeCardStyle = .chat,
         resolvesFileReferences: Bool = true,
         colorize: ((AssistantMarkdownBlock) -> AssistantMarkdownBlock)? = nil) {
        self.codeStyle = codeStyle
        self.resolvesFileReferences = resolvesFileReferences
        self.colorize = colorize
    }

    func reset() {
        state = MarkdownParseState()
        stable = []
        lastText = ""
        generation &+= 1
        isRejected = false
        promotedSnapshotCount = 0
        promotedPrefixText = ""
    }

    func make(text: String,
              typography: TimelineTypographySnapshot) -> AssistantStreamingDocument? {
        guard !isRejected, !text.isEmpty else { return nil }
        if !text.hasPrefix(lastText) { reset() }
        // Promotion lags one batch. The boundary this frame renders with was
        // settled at the end of the previous batch, so anything that completed
        // in this batch is still in the tail and still reveals letter by letter.
        let renderedSnapshotCount = min(promotedSnapshotCount, stable.count)
        let renderedPrefixText = promotedPrefixText
        guard let parsed = try? parseIncremental(text: text, state: state) else {
            isRejected = true
            return nil
        }
        state = parsed.state

        for snapshot in parsed.completed {
            guard let converted = convert(snapshot: snapshot, typography: typography) else {
                isRejected = true
                return nil
            }
            stable.append(converted)
        }
        var tailConverted: [AssistantMarkdownDocumentParser.ConvertedSnapshot] = []
        tailConverted.reserveCapacity(parsed.tailSnapshots.count)
        for snapshot in parsed.tailSnapshots {
            guard let converted = convert(snapshot: snapshot, typography: typography) else {
                isRejected = true
                return nil
            }
            tailConverted.append(converted)
        }
        promotedSnapshotCount = stable.count
        promotedPrefixText = parsed.state.prefixText

        var blocks: [AssistantMarkdownBlock] = []
        var groups: [Int] = []
        var ids: [AssistantBlockID] = []
        var keys: [String] = []
        var digests: [Int] = []
        var renderedStableBlocks = 0
        for snapshot in stable.prefix(renderedSnapshotCount) {
            renderedStableBlocks += snapshot.blocks.count
        }
        func append(_ converted: [AssistantMarkdownDocumentParser.ConvertedSnapshot]) {
            for snapshot in converted {
                for (index, block) in snapshot.blocks.enumerated() {
                    blocks.append(block)
                    groups.append(snapshot.id)
                    ids.append(AssistantBlockID(snapshot: snapshot.id, index: index))
                    keys.append("\(snapshot.id):\(index)")
                    digests.append(snapshot.digest)
                }
            }
        }
        append(stable)
        append(tailConverted)
        lastText = text

        let tailText: String
        if text.hasPrefix(renderedPrefixText) {
            let start = text.index(text.startIndex, offsetBy: renderedPrefixText.count)
            tailText = String(text[start...])
        } else {
            tailText = text
        }

        return AssistantStreamingDocument(
            document: AssistantMarkdownDocument(
                blocks: blocks, blockGroups: groups,
                plainTextLength: text.count,
                blockSpacing: codeStyle.markdownBlockSpacing,
                codeRoles: typography.codeMarkdownRoles,
                blockKeys: keys, blockDigests: digests),
            blockIDs: ids,
            stableBlockIDs: Array(ids.prefix(renderedStableBlocks)),
            stableBlockCount: renderedStableBlocks,
            tailText: tailText,
            generation: generation)
    }

    /// Convert one snapshot with this builder's card style and ink mapping.
    private func convert(snapshot: MarkdownBlockSnapshot,
                         typography: TimelineTypographySnapshot)
        -> AssistantMarkdownDocumentParser.ConvertedSnapshot? {
        #if DEBUG
        CodePageBuildStats.convertCalls += 1
        #endif
        guard let converted = AssistantMarkdownDocumentParser.convert(
            snapshot: snapshot, typography: typography,
            codeStyle: codeStyle) else { return nil }
        guard let colorize else { return converted }
        return AssistantMarkdownDocumentParser.ConvertedSnapshot(
            id: converted.id, digest: converted.digest,
            blocks: converted.blocks.map(colorize))
    }

    private struct ParseResult {
        let state: MarkdownParseState
        let completed: [MarkdownBlockSnapshot]
        let tail: String
        let tailSnapshots: [MarkdownBlockSnapshot]
    }

    /// Same boundary rule as `ChatMarkdownView.parse`: completed text is parsed
    /// once into state, the open tail is parsed per batch.
    private func parseIncremental(text: String,
                                  state: MarkdownParseState) throws -> ParseResult {
        var state = state
        let consumed = state.prefixEnd(text)
        let split = MarkdownStreamSplit.safeSplitIndex(in: text)
            .flatMap { $0 >= consumed ? $0 : nil }

        var completed: [MarkdownBlockSnapshot] = []
        if let split, split > consumed {
            let segment = String(text[consumed..<split])
            #if DEBUG
            CodePageBuildStats.parseBlocksCalls += 1
            CodePageBuildStats.parseBlocksCharacters += segment.count
            #endif
            let raw = try AssistantMarkdownDocumentParser.parseBlocks(
                text: segment,
                resolvesFileReferences: resolvesFileReferences)
            completed = raw.enumerated().map { offset, snapshot in
                MarkdownBlockSnapshot(id: state.nextID + offset,
                                      content: snapshot.content)
            }
            state.blocks.append(contentsOf: completed)
            state.nextID += completed.count
            state.prefixText = String(text[..<split])
        }

        let tail = String(text[(split ?? consumed)...])
        let tailSnapshots: [MarkdownBlockSnapshot]
        if tail.isEmpty {
            tailSnapshots = []
        } else {
            #if DEBUG
            CodePageBuildStats.parseBlocksCalls += 1
            CodePageBuildStats.parseBlocksCharacters += tail.count
            #endif
            let raw = try AssistantMarkdownDocumentParser.parseBlocks(
                text: tail, resolvesFileReferences: resolvesFileReferences)
            tailSnapshots = raw.enumerated().map { offset, snapshot in
                MarkdownBlockSnapshot(id: state.nextID + offset,
                                      content: snapshot.content)
            }
        }
        return ParseResult(state: state, completed: completed,
                           tail: tail, tailSnapshots: tailSnapshots)
    }
}

// MARK: - Official Code text colours

extension AssistantMarkdownDocument {
    /// Map the Chat ink to the official Code colours: body text
    /// `#131313`/`#F9F9F7`, inline code `#184F95`/`#6DA7EC`. The official
    /// theme links use the body colour, and inline code is the only blue.
    /// Colours never change a height, so the measured and drawn documents
    /// stay identical.
    ///
    /// [E] R19 `typography-inline.md` §1.2/§12 — the target build's headings
    /// are Anthropic Sans at weight 550, not the 2026-03 Serif face; this
    /// pass no longer rewrites heading fonts.
    func applyingCodePageTextColors() -> AssistantMarkdownDocument {
        AssistantMarkdownDocument(blocks: Self.styledBlocks(blocks),
                                  blockGroups: blockGroups,
                                  plainTextLength: plainTextLength,
                                  blockSpacing: blockSpacing,
                                  codeRoles: codeRoles,
                                  blockKeys: blockKeys,
                                  blockDigests: blockDigests)
    }

    /// The same ink mapping for one block. The streaming builder colors only
    /// the blocks it just converted, so a batch does not copy the settled
    /// document's attributed strings again.
    static func applyingCodePageTextColors(
        to block: AssistantMarkdownBlock
    ) -> AssistantMarkdownBlock {
        styledBlocks([block]).first ?? block
    }

    private static func styledBlocks(
        _ blocks: [AssistantMarkdownBlock]
    ) -> [AssistantMarkdownBlock] {
        blocks.map { block in
            switch block {
            case .text(let text):
                return .text(AssistantTextBlock(
                    attributed: Self.recolored(text.attributed),
                    headingLevel: text.headingLevel))
            case .list(let list):
                let items = list.items.map {
                    AssistantListBlock.Item(marker: $0.marker,
                                            blocks: styledBlocks($0.blocks))
                }
                return .list(AssistantListBlock(
                    items: items,
                    indent: list.indent,
                    markerGap: list.markerGap,
                    bulletSize: list.bulletSize,
                    bulletCenterX: list.bulletCenterX,
                    itemSpacing: list.itemSpacing,
                    innerSpacing: list.innerSpacing,
                    bodySize: list.bodySize,
                    // The bullet and ordered label are drawn outside the
                    // attributed text, so they need the same body ink the
                    // runs receive below.
                    markerColor: CodePageTheme.markdownTextUIColor))
            case .quote(let quote):
                return .quote(AssistantQuoteBlock(
                    blocks: styledBlocks(quote.blocks),
                    inset: quote.inset,
                    barWidth: quote.barWidth,
                    innerSpacing: quote.innerSpacing,
                    barColor: quote.barColor))
            case .table(let table):
                return .table(AssistantTableBlock(
                    rows: table.rows.map { row in
                        row.map { recolored($0) }
                    },
                    columnWidths: table.columnWidths,
                    rowHeights: table.rowHeights,
                    cellPaddingHorizontal: table.cellPaddingHorizontal,
                    cellPaddingVertical: table.cellPaddingVertical,
                    cornerRadius: table.cornerRadius,
                    headerFillColor: table.headerFillColor,
                    borderColor: table.borderColor))
            default:
                return block
            }
        }
    }

    private static func recolored(_ attributed: NSAttributedString) -> NSAttributedString {
        let output = NSMutableAttributedString(attributedString: attributed)
        let full = NSRange(location: 0, length: output.length)
        output.enumerateAttribute(.font, in: full) { value, range, _ in
            let font = value as? UIFont
            let isMono = font?.fontDescriptor.symbolicTraits
                .contains(.traitMonoSpace) ?? false
            output.addAttribute(
                .foregroundColor,
                value: isMono ? CodePageTheme.inlineCodeTextUIColor
                              : CodePageTheme.markdownTextUIColor,
                range: range)
        }
        return output
    }
}
#endif
