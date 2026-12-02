#if canImport(UIKit)
import SwiftUI
import UIKit

/// The Code page's Markdown text block, built the way the official page builds
/// it: a `UIViewRepresentable` whose synchronous `sizeThatFits` measures the
/// same TextKit document that draws it.
///
/// Official evidence: the Code row is a `UIHostingConfiguration` and SwiftUI
/// asks `MarkdownTextLeafRepresentable` for its size through the
/// `UIViewRepresentable` size witness; the leaf consults its TextKit
/// measurement (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md:149`,
/// `CANONICAL/05-layout-scroll.md:102`). Because the measurement is synchronous,
/// the first fit already sees the real body — the official cell never corrects
/// a settled row.
///
/// The document parser and block views are the ones the Chat page and
/// `CodeMessageHeightMeasurer` already use. That makes the height the first fit
/// reports equal to the height the layout stores, so no later correction (the
/// 3 pt / 1900 pt family) is produced.
struct CodeMarkdownTextLeaf: UIViewRepresentable {
    let text: String
    /// The adapter's typography snapshot. Production always passes it; the
    /// fallback keeps previews and gates honest when they build the row
    /// directly.
    var typography: TimelineTypographySnapshot?
    /// The collection column width. When known, the stack can build its block
    /// views while the cell is still offscreen (configured ahead of its first
    /// layout) instead of in the frame that draws the row.
    var columnWidth: CGFloat?
    /// Whether body text takes the system selection layer (long press, drag
    /// handles, edit menu). The thinking detail turns it off: selecting there
    /// squared the iOS 26 sheet's corners (pp 2026-11-15).
    var allowsSelection = true
    /// The page's router for a link tap inside body text. Returns true when it
    /// handled the URL; false lets the view open it through the system.
    /// Nil keeps the old system-only behaviour.
    var onOpenLink: ((URL) -> Bool)?
    /// Bumped when a live-preview colour changed. The inks are dynamic
    /// colours resolved while drawing, so the leaf only needs a redraw — not
    /// a document rebuild.
    var inkRevision: Int = 0

    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.legibilityWeight) private var legibilityWeight

    init(text: String, typography: TimelineTypographySnapshot?,
         columnWidth: CGFloat? = nil, allowsSelection: Bool = true,
         onOpenLink: ((URL) -> Bool)? = nil, inkRevision: Int = 0) {
        self.text = text
        self.typography = typography
        self.columnWidth = columnWidth
        self.allowsSelection = allowsSelection
        self.onOpenLink = onOpenLink
        self.inkRevision = inkRevision
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var document: AssistantMarkdownDocument?
        var documentKey = ""
        /// Bumped whenever the previous document can no longer be extended
        /// (the text stopped growing at the tail, the typography changed, or a
        /// plain fallback replaced the parsed document). The stack view rebuilds
        /// instead of diffing when this changes.
        var generation = 0
        var builder: AssistantStreamingDocumentBuilder?
        /// The typography revision the builder was created with. A change
        /// rebuilds the builder and clears the memoised block heights.
        var builderRevision: Int?
        /// The builder generation the renderer has consumed. The builder bumps
        /// its own generation when the text stops extending the previous batch.
        var lastBuilderGeneration = -1
        /// Bumped for every new document; the stack view uses it as its cheap
        /// change key instead of comparing the whole reply text.
        var documentRevision = 0
        /// The text the current document was built from.
        var lastParsedText = ""
        /// Per-leaf height memo. Keys carry the block identity and digest, so
        /// this cache can never return a height for different content.
        let heightCache = AssistantMarkdownBlockHeightCache()
    }

    /// The adapter's snapshot is the unscaled official Code scale; this leaf
    /// applies the reader's Dynamic Type setting with the same shared factory
    /// `CodeMessageHeightMeasurer` uses on its `UITraitCollection`. SwiftUI's
    /// `dynamicTypeSize` is mapped to the equivalent UIKit category — the two
    /// sides must resolve the same category or a row would resize after the
    /// first fit.
    private var snapshot: TimelineTypographySnapshot {
        let base: TimelineTypographySnapshot
        if let typography {
            base = typography
        } else {
            base = TimelineChatContentAdapter.typography(
                dynamicType: String(describing: dynamicTypeSize),
                layoutDirection: layoutDirection == .rightToLeft ? 1 : 0,
                boldText: legibilityWeight == .bold,
                scale: CodePageTheme.markdownScale)
        }
        return base.resolvedForCodePage(
            category: dynamicTypeSize.contentSizeCategory)
    }

    private func document(in coordinator: Coordinator) -> AssistantMarkdownDocument? {
        let metrics = snapshot
        let category = dynamicTypeSize.contentSizeCategory

        // The builder holds converted blocks and the ink-mapped attributed
        // strings; a typography change invalidates all of it.
        if coordinator.builderRevision != metrics.revision {
            coordinator.builder = AssistantStreamingDocumentBuilder(
                codeStyle: CodePageTheme.codeCardStyle(category: category),
                colorize: { AssistantMarkdownDocument.applyingCodePageTextColors(to: $0) })
            coordinator.builderRevision = metrics.revision
            coordinator.heightCache.removeAll()
            coordinator.generation &+= 1
            coordinator.lastParsedText = ""
            coordinator.document = nil
            coordinator.documentKey = ""
        }

        guard !text.isEmpty else {
            coordinator.document = nil
            coordinator.documentKey = "empty:\(coordinator.generation)"
            coordinator.lastParsedText = text
            return nil
        }
        if coordinator.lastParsedText == text { return coordinator.document }
        // Only a leaf's first document goes into the shared cache: that is the
        // scroll-in case. A streaming leaf builds a new document every batch,
        // and storing each partial text would only evict finished replies.
        let isFirstDocument = coordinator.lastParsedText.isEmpty
        coordinator.lastParsedText = text

        // A cell that scrolls back in gets a fresh coordinator and used to
        // parse the whole reply again (parser + GitDirectiveParser + font
        // lookups, b1909 scroll stacks). A finished reply's document is
        // immutable, so one parse can serve every leaf showing the same text;
        // sharing it also keeps the attributed strings' identity, which is what
        // the text-height memo keys on. The leaf rebuilds its stack for a
        // shared document, and the next builder batch rebuilds again, because
        // the builder never saw this text.
        let shareKey = CodeMarkdownDocumentShare.Key(
            revision: metrics.revision, category: category,
            incremental: CodeStreamingIncremental.enabled)
        if isFirstDocument,
           let shared = CodeMarkdownDocumentShare.document(text: text, key: shareKey) {
            coordinator.builder?.reset()
            coordinator.lastBuilderGeneration = -1
            coordinator.generation &+= 1
            return installDocument(shared, in: coordinator)
        }
        let built = buildDocument(in: coordinator, metrics: metrics, category: category)
        if isFirstDocument, let built {
            CodeMarkdownDocumentShare.store(built, text: text, key: shareKey)
        }
        return built
    }

    private func buildDocument(in coordinator: Coordinator,
                               metrics: TimelineTypographySnapshot,
                               category: UIContentSizeCategory) -> AssistantMarkdownDocument? {

        guard CodeStreamingIncremental.enabled else {
            return fullDocument(
                in: coordinator, metrics: metrics,
                style: CodePageTheme.codeCardStyle(category: category))
        }
        guard let builder = coordinator.builder else { return nil }
        if let streaming = builder.make(text: text, typography: metrics) {
            // The builder bumps its generation when the text stops extending
            // the previous batch; propagate it so the stack rebuilds instead
            // of diffing two unrelated documents.
            if streaming.generation != coordinator.lastBuilderGeneration {
                coordinator.lastBuilderGeneration = streaming.generation
                coordinator.generation &+= 1
            }
            return installDocument(streaming.document, in: coordinator)
        }
        // A block the converter cannot represent must not erase the whole
        // reply. The TextKit path used to return nil here, which rendered a
        // zero-height text block (the `---` bug class). Render the raw text as
        // one plain paragraph instead and keep the rest of the row visible.
        // The builder marks itself rejected; reset it so the next batch retries
        // from scratch (the pre-incremental path retried on every change and
        // recovered once the unsupported text was replaced).
        builder.reset()
        coordinator.generation &+= 1
        return installDocument(
            Self.plainTextDocument(text, typography: metrics), in: coordinator)
    }

    /// The pre-incremental path: one full parse per text change. Kept behind
    /// `CodeStreamingIncremental.enabled` so a device regression can fall back
    /// without reverting the file.
    private func fullDocument(in coordinator: Coordinator,
                              metrics: TimelineTypographySnapshot,
                              style: AssistantCodeCardStyle) -> AssistantMarkdownDocument {
        let parsed = AssistantMarkdownDocumentParser.make(
            text: text, resolvesFileReferences: true, typography: metrics,
            codeStyle: style)?
            .applyingCodePageTextColors()
        return installDocument(
            parsed ?? Self.plainTextDocument(text, typography: metrics),
            in: coordinator)
    }

    /// Store a newly built document and give it a cheap change key. The stack
    /// only needs to know that this is a different document; the block keys
    /// and digests inside decide what actually gets reused.
    private func installDocument(_ document: AssistantMarkdownDocument,
                                 in coordinator: Coordinator) -> AssistantMarkdownDocument {
        coordinator.document = document
        coordinator.documentRevision &+= 1
        coordinator.documentKey = "d\(coordinator.documentRevision)"
        return document
    }

    private static func plainTextDocument(
        _ text: String, typography: TimelineTypographySnapshot
    ) -> AssistantMarkdownDocument {
        let font = MarkdownFontFactory.font(
            name: CodePageTheme.sansFontName, size: typography.body, weight: 400)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = typography.lineSpacing
        paragraph.paragraphSpacing = typography.paragraphSpacing
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: CodePageTheme.markdownTextUIColor,
            .paragraphStyle: paragraph,
        ])
        return AssistantMarkdownDocument(
            blocks: [.text(AssistantTextBlock(
                attributed: attributed, headingLevel: nil))],
            blockGroups: [0],
            plainTextLength: text.count,
            blockSpacing: CodePageTheme.blockSpacing,
            codeRoles: typography.codeMarkdownRoles)
    }

    func makeUIView(context: Context) -> CodeMarkdownTextStackView {
        let view = CodeMarkdownTextStackView()
        view.backgroundColor = .clear
        view.isOpaque = false
        view.allowsSelection = allowsSelection
        view.onOpenLink = onOpenLink
        return view
    }

    func updateUIView(_ uiView: CodeMarkdownTextStackView, context: Context) {
        uiView.onOpenLink = onOpenLink
        uiView.refreshInk(inkRevision)
        let coordinator = context.coordinator
        let document = document(in: coordinator)
        uiView.install(document: document,
                       key: coordinator.documentKey,
                       displayScale: max(displayScale, 1),
                       generation: coordinator.generation,
                       cache: coordinator.heightCache,
                       typographyRevision: coordinator.builderRevision ?? 0,
                       width: columnWidth)
    }

    func sizeThatFits(_ proposal: ProposedViewSize,
                      uiView: CodeMarkdownTextStackView,
                      context: Context) -> CGSize? {
        let width = proposal.width ?? uiView.bounds.width
        guard width > 0, width.isFinite else { return nil }
        let coordinator = context.coordinator
        let document = document(in: coordinator)
        // Mirror `updateUIView`: the size query may run before the update
        // callback on the first pass.
        if !uiView.matches(documentKey: coordinator.documentKey) {
            uiView.install(document: document,
                           key: coordinator.documentKey,
                           displayScale: max(displayScale, 1),
                           generation: coordinator.generation,
                           cache: coordinator.heightCache,
                           typographyRevision: coordinator.builderRevision ?? 0)
        }
        let height = uiView.prepareAndMeasure(width: width)
        return CGSize(width: width, height: max(0, ceil(height)))
    }
}

/// The UIKit content of one `CodeMarkdownTextLeaf`: the document's blocks in a
/// vertical stack, each at the height `AssistantMarkdownTextLayout` measured.
/// The heights are constraints, exactly like `AssistantMarkdownCell`, so the
/// rendered layout and the value returned by `sizeThatFits` are the same
/// arithmetic.
final class CodeMarkdownTextStackView: UIView {
    private let stack = UIStackView()
    /// Row-level selection across every body text block. Code blocks and
    /// tables stay out: code keeps its copy button, tables keep per-cell
    /// selection.
    private let selectionOverlay = AssistantCompositeSelectionOverlay(frame: .zero)

    /// One installed block. `key` is the block's stable identity and `digest`
    /// the content version; together they decide whether the view can be kept.
    private struct Record {
        let key: String
        var kind: String
        var digest: Int
        let view: UIView
        let constraint: NSLayoutConstraint
        /// The height this block was laid out at, in row coordinates.
        var height: CGFloat
    }

    private var records: [Record] = []
    /// Whether body blocks take the system selection layer. Set before the
    /// first document is installed; block views are built with it.
    var allowsSelection = true {
        didSet { selectionOverlay.configure(allowsSelection: allowsSelection) }
    }
    /// The page's body-link router; see `CodeMarkdownTextLeaf.onOpenLink`.
    var onOpenLink: ((URL) -> Bool)?
    /// A live-preview ink change only needs the glyphs redrawn: the inks are
    /// dynamic `UIColor`s that resolve again while drawing, so the document
    /// and its measurements stay untouched.
    private var appliedInkRevision = 0

    func refreshInk(_ revision: Int) {
        guard revision != appliedInkRevision else { return }
        appliedInkRevision = revision
        redrawSubtree(self)
    }

    private func redrawSubtree(_ view: UIView) {
        view.setNeedsDisplay()
        for subview in view.subviews { redrawSubtree(subview) }
    }
    private var document: AssistantMarkdownDocument?
    private var documentKey = ""
    private var displayScale: CGFloat = 2
    private var builtWidth: CGFloat = -1
    private var builtKey = ""
    private var builtGeneration = -1
    private var generation = 0
    private var cache: AssistantMarkdownBlockHeightCache?
    private var typographyRevision = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        backgroundColor = .clear
        isOpaque = false
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        // Gesture vehicle over the body blocks; it hit-tests to `self` only
        // where a participating text view lies, so code buttons and the table
        // scroll view keep their touches.
        selectionOverlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(selectionOverlay)
        selectionOverlay.configure(allowsSelection: allowsSelection)
        // Body link taps land on the row-level overlay. The page's router gets
        // every scheme (file references included); only an unhandled URL falls
        // back to the system, which is the old behaviour for plain web links.
        selectionOverlay.openLink = { [weak self] url in
            if self?.onOpenLink?(url) == true { return }
            guard let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto", "tel"].contains(scheme) else { return }
            UIApplication.shared.open(url)
        }
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        // The stack's height is the document measurement; the representable's
        // frame is that number too. Keep the pin below required so a subpixel
        // difference cannot break the layout.
        bottom.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            bottom,
        ])

        // Link taps inside body text belong to the row-level selection
        // overlay, the way the official leaf routes them through one
        // interaction (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` §Q6). The
        // old ancestor copy here fired on the first tap of a double tap and
        // opened a link chip before the selection could run.
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// A block build being spread across run-loop turns while the cell is
    /// still offscreen. `layoutSubviews`/`prepareAndMeasure` finish it
    /// synchronously if the row is asked to display first, so the fallback is
    /// exactly the old synchronous build.
    private struct PendingBuild {
        let document: AssistantMarkdownDocument
        let key: String
        let width: CGFloat
        let generation: Int
        let keyed: Bool
        var nextIndex: Int
        let startedAt: CFTimeInterval
    }

    private var pendingBuild: PendingBuild?
    private var chunkScheduled = false
    /// Reset whenever a new spread build starts; see `timeline.leaf.partial`.
    private var partialLogged = false
    private static let minChunkSize = 3
    private static let maxChunkSize = 18
    /// Per-turn budget for the spread build. A big message that only built 3
    /// blocks per turn could still be dozens of blocks behind when its row
    /// reached the viewport, and the forced finish cost up to 52 ms (probe
    /// 2026-11-25). Building more per offscreen turn shortens that lead
    /// without turning one turn into a frame drop.
    ///
    /// Raised from 4 ms with a third-per-turn ramp after the b1625 scroll
    /// report: the prebuild still left 14.5 ms of forced finish at entry and
    /// one 20.6 ms fresh build, i.e. the prefetch window was not being used
    /// up. 6 ms is still under one 120 Hz frame (8.3 ms) even with the scroll
    /// itself on screen.
    private static let chunkBudget: CFTimeInterval = 0.006

    /// The latest document. Building normally happens on the next layout pass,
    /// when the representable has its real width. When the adapter already
    /// knows the column width and the cell is offscreen (the list configures
    /// hosting content well before its first layout), the build starts here
    /// and runs in small chunks on successive run-loop turns.
    func install(document: AssistantMarkdownDocument?, key: String,
                 displayScale: CGFloat, generation: Int,
                 cache: AssistantMarkdownBlockHeightCache?,
                 typographyRevision: Int,
                 width: CGFloat? = nil) {
        self.document = document
        self.documentKey = key
        self.displayScale = displayScale
        self.generation = generation
        self.cache = cache
        self.typographyRevision = typographyRevision
        if let width, width > 0, width.isFinite,
           window == nil,
           let document,
           document.blocks.count > Self.minChunkSize * 2,
           key != builtKey || abs(width - builtWidth) > 0.5 {
            // The same content may arrive again while its chunks are running
            // (SwiftUI re-runs the update); keep the in-flight build.
            if let pending = pendingBuild, pending.key == key,
               abs(pending.width - width) <= 0.5 {
                return
            }
            pendingBuild = nil
            removeRecords(from: 0)
            selectionOverlay.endSelection()
            refreshSelectionOverlay()
            builtKey = ""
            builtWidth = -1
            builtGeneration = -1
            partialLogged = false
            pendingBuild = PendingBuild(
                document: document,
                key: key,
                width: width,
                generation: generation,
                keyed: document.blockKeys.count == document.blocks.count
                    && document.blockDigests.count == document.blocks.count,
                nextIndex: 0,
                startedAt: CACurrentMediaTime())
            scheduleNextChunk()
        }
        setNeedsLayout()
    }

    private func scheduleNextChunk() {
        guard !chunkScheduled else { return }
        chunkScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.chunkScheduled = false
            self.buildNextChunk()
        }
    }

    private func buildNextChunk() {
        guard var pending = pendingBuild else { return }
        // A row that reached the screen more than a second ago and is still
        // filling in means the spread build is not keeping up — the sliced
        // first frame (`applyDocument`) would leave it visibly incomplete.
        // One line per pending build; release builds only.
        if window != nil, !partialLogged,
           CACurrentMediaTime() - pending.startedAt > 1 {
            partialLogged = true
            ClientDiagnosticsLog.shared.record(
                kind: "timeline.leaf.partial",
                detail: ["built": String(pending.nextIndex),
                         "total": String(pending.document.blocks.count),
                         "width": String(Int(pending.width.rounded()))],
                dedupe: false)
        }
        var built = 0
        let remaining = pending.document.blocks.count - pending.nextIndex
        // Finish large documents in fewer turns: a quarter of what is left,
        // clamped to [min, max], and never past the per-turn budget (the
        // minimum still runs so progress cannot stall).
        let target = min(Self.maxChunkSize,
                         max(Self.minChunkSize, remaining / 3))
        let deadline = CACurrentMediaTime() + Self.chunkBudget
        while pending.nextIndex < pending.document.blocks.count,
              built < target {
            appendPendingRecord(&pending)
            built += 1
            if built >= Self.minChunkSize, CACurrentMediaTime() >= deadline { break }
        }
        pendingBuild = pending
        if pending.nextIndex >= pending.document.blocks.count {
            finishPendingBuild()
        } else {
            scheduleNextChunk()
        }
    }

    private func appendPendingRecord(_ pending: inout PendingBuild) {
        let index = pending.nextIndex
        let block = pending.document.blocks[index]
        let key = pending.keyed
            ? pending.document.blockKeys[index]
            : "unkeyed:\(index)"
        let digest = pending.keyed ? pending.document.blockDigests[index] : 0
        appendRecord(block: block, key: key, digest: digest, width: pending.width)
        pending.nextIndex += 1
    }

    /// Finish any spread-out build now. Called before the synchronous paths so
    /// a row that reaches the viewport early still displays completely.
    private func finishPendingBuild() {
        guard var pending = pendingBuild else { return }
        while pending.nextIndex < pending.document.blocks.count {
            appendPendingRecord(&pending)
        }
        pendingBuild = nil
        builtWidth = pending.width
        builtKey = pending.key
        builtGeneration = pending.generation
        updateSpacing(document: pending.document)
        refreshSelectionOverlay()
        #if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "leaf.prebuildLead", seconds: CACurrentMediaTime() - pending.startedAt)
        #endif
        setNeedsDisplay()
    }

    /// Whether the given document identity is already installed. `sizeThatFits`
    /// asks this before re-installing, so repeated size queries do not request
    /// a layout pass on every call.
    func matches(documentKey: String) -> Bool {
        self.documentKey == documentKey
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        selectionOverlay.frame = bounds
        let width = bounds.width
        guard width > 0 else { return }
        finishPendingBuild()
        refreshSelectionOverlay()
        let widthChanged = abs(width - builtWidth) > 0.5
        guard widthChanged || documentKey != builtKey else { return }
        builtWidth = width
        builtKey = documentKey
        applyDocument(width: width, widthChanged: widthChanged)
    }

    /// Build (or update) the block views at `width` and return their total
    /// height. The representable calls this from `sizeThatFits`, so the row
    /// height comes from the views that will draw — one TextKit layout per
    /// block, reused by drawing (the official leaf's `measuredSizes`
    /// contract). `layoutSubviews` then only places frames.
    func prepareAndMeasure(width: CGFloat) -> CGFloat {
        guard width > 0, width.isFinite else { return 0 }
        finishPendingBuild()
        let widthChanged = abs(width - builtWidth) > 0.5
        if widthChanged || documentKey != builtKey {
            builtWidth = width
            builtKey = documentKey
            applyDocument(width: width, widthChanged: widthChanged)
        }
        refreshSelectionOverlay()
        var total = records.reduce(0) { $0 + $1.height }
        // `updateSpacing` places inter-block gaps; the document measurement
        // includes them, so the sum must too.
        if let document, records.count == document.blocks.count, records.count > 1 {
            for index in 1..<records.count {
                total += AssistantMarkdownTextLayout.topLevelSpacing(
                    after: index - 1, in: document)
            }
        }
        return total
    }

    /// Only the table's cell text views install their own system selection;
    /// every other text block is driven by the row-level overlay, so its own
    /// interaction stays off. Code keeps its copy button.
    private func enableBlockInteractions(in view: UIView,
                                         insideTable: Bool = false) {
        if view is AssistantCodeBlockView { return }
        let inTable = insideTable || view is AssistantTableBlockView
        if inTable, let textView = view as? AssistantMarkdownBlockTextView {
            textView.enableTextInteraction(allowsSelection: allowsSelection)
            return
        }
        for subview in view.subviews {
            enableBlockInteractions(in: subview, insideTable: inTable)
        }
    }

    private struct SelectionParticipant {
        let view: AssistantMarkdownBlockTextView
        /// List and quote items end with one newline; paragraphs with a
        /// blank line. The overlay uses this to rebuild copied text.
        let inList: Bool
        /// A content signature: the record digest for paragraphs, or the
        /// view's own text hash for list/quote items (their record digest
        /// changes when a later item streams in). A changed signature under a
        /// live selection means the text the reader pointed at was replaced.
        let signature: Int
    }

    /// Collect the body text views in document order and hand them to the
    /// overlay. Code and table subtrees are not participants.
    private func refreshSelectionOverlay() {
        var participants: [SelectionParticipant] = []
        participants.reserveCapacity(records.count)
        for record in records {
            let inList = record.kind == "list" || record.kind == "quote"
            collectSelectionTextViews(in: record.view, insideList: inList,
                                      recordSignature: record.digest,
                                      into: &participants)
        }
        var separators: [String] = []
        if participants.count > 1 {
            separators.reserveCapacity(participants.count - 1)
            for index in 0..<(participants.count - 1) {
                let lineBreak = participants[index].inList
                    || participants[index + 1].inList
                separators.append(lineBreak ? "\n" : "\n\n")
            }
        }
        selectionOverlay.setParticipants(participants.map(\.view),
                                         separators: separators,
                                         signatures: participants.map(\.signature))
    }

    private func collectSelectionTextViews(in view: UIView, insideList: Bool,
                                           recordSignature: Int,
                                           into result: inout [SelectionParticipant]) {
        if view is AssistantCodeBlockView || view is AssistantTableBlockView {
            return
        }
        if let textView = view as? AssistantMarkdownBlockTextView {
            // A list/quote record gains items while streaming without touching
            // the earlier items; its record digest changes for every item
            // then. Sign the view's own text instead, so only the blocks whose
            // text changed lose the live selection. Paragraph records already
            // are one view per record, where the record digest is the block.
            let signature = insideList
                ? textView.sourceTextSignature
                : recordSignature
            result.append(SelectionParticipant(view: textView, inList: insideList,
                                              signature: signature))
            return
        }
        for subview in view.subviews {
            collectSelectionTextViews(in: subview, insideList: insideList,
                                      recordSignature: recordSignature,
                                      into: &result)
        }
    }

    #if DEBUG
    var debugSelectionOverlay: AssistantCompositeSelectionOverlay {
        selectionOverlay
    }
    #endif

    #if DEBUG
    /// M3 gate: the row-level selection layer, its participants, and whether
    /// the system interaction was installed.
    var debugSelectionParticipantCount: Int {
        selectionOverlay.debugParticipantCount
    }
    var debugSelectionHasInteraction: Bool {
        selectionOverlay.debugHasSelectionInteraction
    }
    #endif

    /// Keep the blocks whose identity survived the batch, update only the
    /// content that changed, and append the new tail. The official cell keeps
    /// its `MarkdownTextCellRow.leaves` the same way; a full rebuild happens
    /// only when the document's generation changed (a correction, a typography
    /// change, or a fallback document without block identities).
    private func applyDocument(width: CGFloat, widthChanged: Bool) {
        #if AA_TIMELINE_PROBE
        let buildStart = CACurrentMediaTime()
        defer {
            TimelineProbeStore.shared.noteStage(
                "codeStack.build", seconds: CACurrentMediaTime() - buildStart)
        }
        #endif
        guard let document else {
            UIView.performWithoutAnimation { removeRecords(from: 0) }
            builtGeneration = generation
            refreshSelectionOverlay()
            return
        }
        // A row that reaches its first layout with the spread build still in
        // flight continues that build for one bounded slice instead of paying
        // the whole document on the entry frame (b1625: `codeStack.build`
        // 20.6 ms max, `leaf.prebuildLead` 14.5 ms of forced finish). The next
        // layout pass picks up where this one stopped, so the row fills in
        // over a frame or two; its height is already the document's height.
        if let pending = pendingBuild, pending.key == documentKey,
           abs(pending.width - width) <= 0.5 {
            var continuing = pending
            let deadline = CACurrentMediaTime() + Self.chunkBudget
            while continuing.nextIndex < continuing.document.blocks.count,
                  CACurrentMediaTime() < deadline {
                appendPendingRecord(&continuing)
            }
            pendingBuild = continuing
            if continuing.nextIndex >= continuing.document.blocks.count {
                finishPendingBuild()
            } else {
                scheduleNextChunk()
            }
            return
        }
        let blocks = document.blocks
        let keys = document.blockKeys
        let digests = document.blockDigests
        let keyed = keys.count == blocks.count && digests.count == blocks.count
        guard keyed, CodeStreamingIncremental.enabled,
              builtGeneration == generation else {
            rebuild(document, width: width)
            return
        }
        #if DEBUG
        CodePageBuildStats.incrementalUpdates += 1
        #endif

        UIView.performWithoutAnimation {
            // Longest prefix whose block identity survived the batch.
            var keep = min(records.count, blocks.count)
            var index = 0
            while index < keep, records[index].key == keys[index] { index += 1 }
            keep = index
            removeRecords(from: keep)

            for index in 0..<keep {
                updateRecord(at: index, block: blocks[index], digest: digests[index],
                             width: width, widthChanged: widthChanged)
            }
            for index in keep..<blocks.count {
                appendRecord(block: blocks[index], key: keys[index],
                             digest: digests[index], width: width)
            }
            updateSpacing(document: document)
        }
        builtGeneration = generation
        refreshSelectionOverlay()
    }

    private func rebuild(_ document: AssistantMarkdownDocument, width: CGFloat) {
        #if DEBUG
        CodePageBuildStats.fullRebuilds += 1
        #endif
        // A rebuild replaces every block view; offsets into the old document
        // are meaningless against the new one even when the lengths match.
        selectionOverlay.endSelection()
        UIView.performWithoutAnimation {
            removeRecords(from: 0)
            let keys = document.blockKeys
            let digests = document.blockDigests
            let keyed = keys.count == document.blocks.count
                && digests.count == document.blocks.count
            for (index, block) in document.blocks.enumerated() {
                if keyed {
                    appendRecord(block: block, key: keys[index],
                                 digest: digests[index], width: width)
                } else {
                    // A document without block identities (the plain
                    // fallback) is rebuilt as a whole on every change.
                    appendRecord(block: block, key: "unkeyed:\(index)",
                                 digest: 0, width: width)
                }
            }
            updateSpacing(document: document)
        }
        builtGeneration = generation
        refreshSelectionOverlay()
    }

    /// One view for a block, with its measured height installed as a required
    /// constraint. The height comes from the same function the representable's
    /// `sizeThatFits` sums.
    private func makeRecord(block: AssistantMarkdownBlock, key: String,
                            digest: Int, width: CGFloat) -> Record {
        let made = AssistantMarkdownBlockViewFactory.make(
            block, width: width, displayScale: displayScale,
            interactiveText: true,
            key: key, digest: digest,
            typographyRevision: typographyRevision, cache: cache)
        // Table cells get their own single-block selection; the row's body
        // text is driven by the selection overlay. Fenced code owns its copy
        // button and horizontal scroll, so that subtree stays inert.
#if AA_TIMELINE_PROBE
        let interactionStart = CACurrentMediaTime()
#endif
        enableBlockInteractions(in: made.view)
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "block.interaction", seconds: CACurrentMediaTime() - interactionStart)
        let constraintStart = CACurrentMediaTime()
#endif
        let constraint = made.view.heightAnchor.constraint(equalToConstant: made.height)
        constraint.isActive = true
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "block.constraints", seconds: CACurrentMediaTime() - constraintStart)
#endif
        return Record(key: key, kind: block.kindName, digest: digest,
                      view: made.view, constraint: constraint,
                      height: made.height)
    }

    private func appendRecord(block: AssistantMarkdownBlock, key: String,
                              digest: Int, width: CGFloat) {
        let record = makeRecord(block: block, key: key, digest: digest, width: width)
#if AA_TIMELINE_PROBE
        let addStart = CACurrentMediaTime()
#endif
        stack.addArrangedSubview(record.view)
#if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "block.addSubview", seconds: CACurrentMediaTime() - addStart)
#endif
        records.append(record)
    }

    private func replaceRecord(at index: Int, block: AssistantMarkdownBlock,
                               key: String, digest: Int, width: CGFloat) {
        let old = records[index]
        let record = makeRecord(block: block, key: key, digest: digest, width: width)
        old.constraint.isActive = false
        stack.removeArrangedSubview(old.view)
        old.view.removeFromSuperview()
        stack.insertArrangedSubview(record.view, at: index)
        records[index] = record
    }

    private func removeRecords(from index: Int) {
        guard index < records.count else { return }
        for record in records[index...].reversed() {
            record.constraint.isActive = false
            stack.removeArrangedSubview(record.view)
            record.view.removeFromSuperview()
        }
        records.removeSubrange(index...)
    }

    /// Update one block whose identity survived. Text, code and table views
    /// update in place; the remaining containers (list/quote/image/math) are
    /// replaced until each grows its own incremental path.
    private func updateRecord(at index: Int, block: AssistantMarkdownBlock,
                              digest: Int, width: CGFloat, widthChanged: Bool) {
        let record = records[index]
        guard record.kind == block.kindName else {
            replaceRecord(at: index, block: block, key: record.key,
                          digest: digest, width: width)
            return
        }
        switch block {
        case .text(let text):
            guard let view = record.view.assistantMarkdownTextView else {
                replaceRecord(at: index, block: block, key: record.key,
                              digest: digest, width: width)
                return
            }
            if record.digest != digest {
                view.attributedText = text.attributed
            }
            if record.digest != digest || widthChanged {
                // Same rule as the factory: the width-explicit measurement is
                // the height. The view's own `usageBounds` collapses to one
                // line while the view has no bounds yet (device 2026-11-07
                // 01:30), so it is only a fallback.
                let structural = height(of: block, key: record.key,
                                        digest: digest, width: width)
                let resolved: CGFloat
                if structural > 0 {
                    view.prepareLayout(width: width)
                    resolved = structural
                } else {
                    resolved = view.measuredHeight(
                        width: width, displayScale: displayScale)
                }
                record.constraint.constant = resolved
                records[index].height = resolved
            }
        case .code(let code):
            guard let view = record.view as? AssistantCodeBlockView else {
                replaceRecord(at: index, block: block, key: record.key,
                              digest: digest, width: width)
                return
            }
            if record.digest != digest {
                let updated = view.update(codeBlock: code)
                record.constraint.constant = updated
                records[index].height = updated
            }
        case .table(let table):
            guard let view = record.view as? AssistantTableBlockView else {
                replaceRecord(at: index, block: block, key: record.key,
                              digest: digest, width: width)
                return
            }
            if record.digest != digest || widthChanged {
                // Reuse the cell text views while the column widths survive;
                // only changed cells get new text. A streaming table no longer
                // rebuilds one TextKit view per cell on every delta.
                let updated = view.update(table: table)
                // Cells created by this revision have not seen the record-time
                // walk; enabling again is a no-op for the existing ones.
                enableBlockInteractions(in: record.view)
                let structural = height(of: block, key: record.key,
                                        digest: digest, width: width)
                let resolved = structural > 0 ? structural : updated
                record.constraint.constant = resolved
                records[index].height = resolved
            }
        case .divider:
            break
        case .list, .quote, .image, .math:
            if record.digest != digest || widthChanged {
                replaceRecord(at: index, block: block, key: record.key,
                              digest: digest, width: width)
                return
            }
        }
        records[index].digest = digest
    }

    private func height(of block: AssistantMarkdownBlock, key: String,
                        digest: Int, width: CGFloat) -> CGFloat {
        AssistantMarkdownTextLayout.height(
            of: block, width: width, displayScale: displayScale,
            key: key, digest: digest,
            typographyRevision: typographyRevision, cache: cache)
    }

    /// Textual collapses adjacent block margins (max, not sum); the
    /// measurement path uses the same rule, so the stack must too.
    private func updateSpacing(document: AssistantMarkdownDocument) {
        guard records.count == document.blocks.count else { return }
        for index in 1..<max(1, document.blocks.count) {
            guard records.indices.contains(index - 1) else { break }
            stack.setCustomSpacing(
                AssistantMarkdownTextLayout.topLevelSpacing(after: index - 1, in: document),
                after: records[index - 1].view)
        }
    }

    #if DEBUG
    /// Gate probes: the streaming path must keep the same view instances for
    /// blocks whose keys survive, and only append new ones.
    var debugBlockViews: [UIView] { records.map(\.view) }
    var debugRecordKeys: [String] { records.map(\.key) }
    #endif
}

nonisolated extension DynamicTypeSize {
    /// SwiftUI's size ladder → the UIKit category the measurer reads.
    ///
    /// `CodeMarkdownTextLeaf` scales from this category and
    /// `CodeMessageHeightMeasurer` scales from
    /// `UITraitCollection.preferredContentSizeCategory`; both must name the
    /// same step of the ladder.
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: return .extraSmall
        case .small: return .small
        case .medium: return .medium
        case .large: return .large
        case .xLarge: return .extraLarge
        case .xxLarge: return .extraExtraLarge
        case .xxxLarge: return .extraExtraExtraLarge
        case .accessibility1: return .accessibilityMedium
        case .accessibility2: return .accessibilityLarge
        case .accessibility3: return .accessibilityExtraLarge
        case .accessibility4: return .accessibilityExtraExtraLarge
        case .accessibility5: return .accessibilityExtraExtraExtraLarge
        // SwiftUI exposes the reverse mapping (`DynamicTypeSize(_:
        // UIContentSizeCategory)`) but not this direction; future ladder steps
        // fall back to the standard body size.
        @unknown default: return .large
        }
    }
}
#endif


/// Parsed Code-page documents shared across leaves and the height measurer,
/// keyed by the full text and everything else the build reads (typography
/// revision, Dynamic Type category, incremental switch).
///
/// b1920: a 48-entry LRU missed on nearly every landing of a long session
/// (cPx7 1867 rows, SI8t 3000 rows), so `measureSynchronously` re-parsed
/// replies (`AssistantMarkdownDocumentParser.make`, `GitDirectiveParser`) on
/// the drawer-close frame. The share is now bounded by total text length so
/// the last few sessions stay parsed; it empties on a memory warning.
/// `CodeMeasureCaches.enabled = NO` restores the old 48-entry bound.
@MainActor
enum CodeMarkdownDocumentShare {
    struct Key: Hashable {
        let revision: Int
        let category: UIContentSizeCategory
        let incremental: Bool
    }

    private struct Entry {
        let text: String
        let key: Key
        let document: AssistantMarkdownDocument
        let cost: Int
        var lastUse: UInt64
    }

    private static let legacyCapacity = 48
    /// Upper bound on entries, so a session of tiny replies cannot grow the
    /// dictionary without limit.
    private static let entryCapacity = 4096
    /// Total UTF-16 length of the shared texts (about 2 MB of text; the
    /// parsed documents with their attributed strings are a small multiple).
    private static let costBudget = 1_000_000
    /// Texts shorter than this are cheap to parse and would only churn the LRU.
    private static let minimumLength = 64
    private static var entries: [Int: Entry] = [:]
    private static var totalCost = 0
    private static var tick: UInt64 = 0
    private static var observesMemoryWarnings = false

    private static func slot(_ text: String, _ key: Key) -> Int {
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(key)
        return hasher.finalize()
    }

    static func document(text: String, key: Key) -> AssistantMarkdownDocument? {
        guard text.utf16.count >= minimumLength else { return nil }
        let id = slot(text, key)
        guard var entry = entries[id], entry.key == key, entry.text == text else { return nil }
        tick &+= 1
        entry.lastUse = tick
        entries[id] = entry
        return entry.document
    }

    static func store(_ document: AssistantMarkdownDocument, text: String, key: Key) {
        let cost = text.utf16.count
        guard cost >= minimumLength else { return }
        observeMemoryWarningsIfNeeded()
        let id = slot(text, key)
        tick &+= 1
        if let old = entries[id] { totalCost -= old.cost }
        entries[id] = Entry(text: text, key: key, document: document,
                            cost: cost, lastUse: tick)
        totalCost += cost
        trim()
    }

    static func removeAll() {
        entries.removeAll()
        totalCost = 0
    }

    /// Drops the least recently used quarter in one pass when over a bound,
    /// so a lookup never walks the whole share.
    private static func trim() {
        let countLimit = CodeMeasureCaches.enabled ? entryCapacity : legacyCapacity
        let costLimit = CodeMeasureCaches.enabled ? costBudget : Int.max
        guard entries.count > countLimit || totalCost > costLimit else { return }
        let sorted = entries.sorted { $0.value.lastUse < $1.value.lastUse }
        let countTarget = CodeMeasureCaches.enabled ? countLimit * 3 / 4 : countLimit
        let costTarget = CodeMeasureCaches.enabled ? costLimit / 4 * 3 : costLimit
        for (id, entry) in sorted {
            guard entries.count > countTarget || totalCost > costTarget else { break }
            entries[id] = nil
            totalCost -= entry.cost
        }
    }

    private static func observeMemoryWarningsIfNeeded() {
        guard !observesMemoryWarnings else { return }
        observesMemoryWarnings = true
        NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { removeAll() }
        }
    }
}
