#if canImport(UIKit)
import SwiftUI
import Textual
import UIKit

/// Builds the UIKit view for one block and returns the height it was laid out
/// at. Callers install the height as a required constraint, so the view, the
/// cell's content fitting and `TimelineListLayout` all read one number.
@MainActor
enum AssistantMarkdownBlockViewFactory {
    static func make(_ block: AssistantMarkdownBlock,
                     width: CGFloat,
                     displayScale: CGFloat,
                     interactiveText: Bool = false,
                     key: String? = nil,
                     digest: Int = 0,
                     typographyRevision: Int = 0,
                     cache: AssistantMarkdownBlockHeightCache? = nil) -> (view: UIView, height: CGFloat) {
        #if DEBUG
        CodePageBuildStats.blockViewCreations += 1
        #endif
        #if AA_TIMELINE_PROBE
        let makeStart = CACurrentMediaTime()
        defer {
            TimelineProbeStore.shared.noteStage(
                "block.make", seconds: CACurrentMediaTime() - makeStart)
        }
        let heightStart = CACurrentMediaTime()
        #endif
        // `sizeThatFits` measured this document with the same per-block memo
        // immediately before the layout pass builds the views. The old call
        // here bypassed that memo and laid every block out a second time on
        // the scroll frame — the device probe's text-layout hitches.
        let height = AssistantMarkdownTextLayout.height(
            of: block, width: width, displayScale: displayScale,
            key: key, digest: digest,
            typographyRevision: typographyRevision, cache: cache)
        #if AA_TIMELINE_PROBE
        TimelineProbeStore.shared.noteStage(
            "block.height", seconds: CACurrentMediaTime() - heightStart)
        #endif
        switch block {
        case .text(let text):
            #if AA_TIMELINE_PROBE
            let initStart = CACurrentMediaTime()
            #endif
            let view = AssistantMarkdownTextBlockView(interactive: interactiveText)
            #if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteStage(
                "textView.init", seconds: CACurrentMediaTime() - initStart)
            let assignStart = CACurrentMediaTime()
            #endif
            view.textView.attributedText = text.attributed
            #if AA_TIMELINE_PROBE
            TimelineProbeStore.shared.noteStage(
                "text.assign", seconds: CACurrentMediaTime() - assignStart)
            #endif
            // The view's own layout is only trustworthy once its bounds match
            // the row width. Before that TextKit lays out the visible line
            // only, and `usageBoundsForTextContainer` collapses to a one-line
            // height (device 2026-11-07 01:30: every paragraph clipped after
            // its first line). The detached measurement above is
            // width-explicit, so it is the height the row is built with.
            if height > 0 {
                // Hand the width to the container only; laying the text out
                // here as well would make every text block two layouts.
                view.textView.prepareLayout(width: width)
                return (view, height)
            }
            return (view, view.textView.measuredHeight(
                width: width, displayScale: displayScale))
        case .list(let list):
            return (AssistantListBlockView(list: list, width: width,
                                           displayScale: displayScale,
                                           interactiveText: interactiveText), height)
        case .quote(let quote):
            return (AssistantQuoteBlockView(quote: quote, width: width,
                                            displayScale: displayScale,
                                            interactiveText: interactiveText), height)
        case .code(let code):
            // The height above already laid the source out at unbounded width;
            // hand that size to the card so its init does not repeat it.
            let textSize = AssistantMarkdownTextLayout.cachedIntrinsicSize(
                of: code.code, displayScale: displayScale, key: key,
                digest: digest, typographyRevision: typographyRevision)
            return (AssistantCodeBlockView(codeBlock: code, width: width,
                                           displayScale: displayScale,
                                           textSize: textSize), height)
        case .table(let table):
            return (AssistantTableBlockView(table: table, width: width,
                                            displayScale: displayScale), height)
        case .image(let image):
            let view = AssistantImageBlockView(
                image: image,
                size: image.reservedSize(columnWidth: width),
                height: height)
            return (view, height)
        case .math(let math):
            let view = AssistantMathBlockView(
                math: math, columnWidth: width, height: height)
            return (view, height)
        case .divider:
            return (AssistantDividerBlockView(), height)
        }
    }
}

/// Body-text block with 4 pt of extra drawing room on each side.
///
/// The inline-code chip is drawn 4 pt past the code run on both sides. A
/// `UITextView`'s `draw(_:)` is clipped to its bounds, so a chip that starts
/// a line used to lose its rounded cap and its left padding. The official
/// renderer (`ClaudeCoreUI.InlineCodeChips.Renderer`) paints the same rect
/// outside the text layout; here a sibling overlay does it instead, while the
/// transparent text view sits on top and keeps the text layout untouched
/// (`AssistantMarkdownTextLayout.height(of:)` still measures the same width).
final class AssistantMarkdownTextBlockView: UIView {
    let textView: AssistantMarkdownBlockTextView
    private let chipOverlay = AssistantInlineCodeChipOverlayView()

    init(interactive: Bool) {
        textView = AssistantMarkdownBlockTextView(interactive: interactive)
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        chipOverlay.textView = textView
        // Overlay first: chips must sit under the glyphs.
        addSubview(chipOverlay)
        addSubview(textView)
        textView.chipOverlay = chipOverlay
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        textView.frame = bounds
        let room = CodePageTheme.inlineCodeChipHorizontalPadding
        chipOverlay.frame = CGRect(x: -room, y: 0,
                                   width: bounds.width + room * 2,
                                   height: bounds.height)
        chipOverlay.setNeedsDisplay()
    }
}

/// Draws the chip decoration behind `AssistantMarkdownTextBlockView`'s text
/// view. The overlay starts 4 pt left of the text view, so the text
/// container's origin is at x = 4 in overlay coordinates.
final class AssistantInlineCodeChipOverlayView: UIView {
    weak var textView: AssistantMarkdownBlockTextView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        guard let textView,
              let attributed = textView.attributedText,
              let manager = textView.textLayoutManager,
              AssistantInlineCodeChipRenderer.containsChip(attributed) else { return }
        AssistantInlineCodeChipRenderer.drawChips(
            in: attributed,
            layoutManager: manager,
            origin: CGPoint(x: CodePageTheme.inlineCodeChipHorizontalPadding, y: 0),
            traitCollection: traitCollection)
    }
}

extension UIView {
    /// The text view behind a markdown text block, whether the block is the
    /// bare view or the chip-overlay container.
    var assistantMarkdownTextView: AssistantMarkdownBlockTextView? {
        if let textView = self as? AssistantMarkdownBlockTextView { return textView }
        return (self as? AssistantMarkdownTextBlockView)?.textView
    }

    /// The layer the streaming reveal masks. When the text view lives in the
    /// chip-overlay container, masking the container covers the chips and the
    /// glyphs together; without the container it stays the text view itself.
    var assistantMarkdownMaskHost: UIView {
        (superview as? AssistantMarkdownTextBlockView) ?? self
    }
}

/// Textual's default thematic break: a hairline in `DynamicColor.grid`
/// (210/210/215 light, 66/66/69 dark) vertically centred in a 1pt frame.
final class AssistantDividerBlockView: UIView {
    init() {
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ rect: CGRect) {
        let scale = traitCollection.displayScale > 0
            ? traitCollection.displayScale : 1
        let line = 1 / scale
        let color = UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 66 / 255, green: 66 / 255, blue: 69 / 255, alpha: 1)
                : UIColor(red: 210 / 255, green: 210 / 255, blue: 215 / 255, alpha: 1)
        }
        color.resolvedColor(with: traitCollection).setFill()
        UIRectFill(CGRect(x: 0, y: (bounds.height - line) / 2,
                          width: bounds.width, height: line))
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previous) {
            setNeedsDisplay()
        }
    }
}

/// One Markdown image. The legacy attachment view is hosted at its reserved
/// footprint, so a slow/failed load never changes the block height. Interaction
/// (preview, file open, retry) stays inside that view.
final class AssistantImageBlockView: UIView {
    private let host: UIHostingController<AnyView>

    init(image: AssistantImageBlock, size: CGSize, height: CGFloat) {
        // The live color scheme arrives through the hosted view's own
        // environment; the stored copy only provides the defaults the legacy
        // loader used.
        let attachment = ChatMarkdownImageAttachment(
            url: image.url,
            description: image.description,
            colors: ColorEnvironmentValues())
        host = UIHostingController(rootView: AnyView(attachment.body))
        super.init(frame: .zero)
        backgroundColor = .clear
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            // The legacy attachment is `min(420, column) × (0.75×width | 68)`.
            // Pinning the hosted view keeps a wide column from stretching it.
            host.view.widthAnchor.constraint(equalToConstant: size.width),
            // `height` is the layout's own rounded number, so the cell's
            // required height and this view can never disagree.
            host.view.heightAnchor.constraint(equalToConstant: height),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    #if DEBUG
    var debugHostSize: CGSize { host.view.bounds.size }
    #endif
}

/// One display formula, centered like Textual's `MathBlock`.
final class AssistantMathBlockView: UIView {
    private let host: UIHostingController<TextualMathView>

    init(math: AssistantMathBlock, columnWidth: CGFloat, height: CGFloat) {
        host = UIHostingController(rootView: TextualMathView(
            latex: math.latex, isBlock: true, fontSize: math.fontSize))
        super.init(frame: .zero)
        backgroundColor = .clear
        let metrics = math.metrics(columnWidth: columnWidth)
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.centerXAnchor.constraint(equalTo: centerXAnchor),
            host.view.topAnchor.constraint(equalTo: topAnchor),
            host.view.widthAnchor.constraint(
                equalToConstant: max(0, min(metrics.size.width, columnWidth))),
            host.view.heightAnchor.constraint(equalToConstant: height),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One list block. Items are rows in a vertical stack; the marker lives in the
/// item's leading indent, and the item's blocks use the remaining width. This
/// is the same shape as Textual's `BlockVStack` of list items.
final class AssistantListBlockView: UIView {
    private let list: AssistantListBlock
    private let stack = UIStackView()
    private var rowHeights: [NSLayoutConstraint] = []

    init(list: AssistantListBlock, width: CGFloat, displayScale: CGFloat,
         interactiveText: Bool = false) {
        self.list = list
        super.init(frame: .zero)
        backgroundColor = .clear
        stack.axis = .vertical
        stack.alignment = .fill
        stack.distribution = .fill
        stack.spacing = list.itemSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            bottom,
        ])

        for item in list.items {
            let row = AssistantListItemRowView(item: item, list: list,
                                               width: width, displayScale: displayScale,
                                               interactiveText: interactiveText)
            stack.addArrangedSubview(row)
            let height = row.contentHeight
            let constraint = row.heightAnchor.constraint(equalToConstant: height)
            constraint.isActive = true
            rowHeights.append(constraint)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// One row: marker in the indent column, content stack in the text column.
final class AssistantListItemRowView: UIView {
    let contentHeight: CGFloat

    private let list: AssistantListBlock
    private let marker: AssistantListBlock.Marker
    private let contentIndent: CGFloat
    private let bullet = UIView()
    private let orderedLabel = UILabel()

    init(item: AssistantListBlock.Item,
         list: AssistantListBlock,
         width: CGFloat,
         displayScale: CGFloat,
         interactiveText: Bool = false) {
        self.list = list
        self.marker = item.marker
        self.contentIndent = list.contentIndent(for: item.marker)
        let contentWidth = max(0, width - contentIndent)
        self.contentHeight = AssistantMarkdownTextLayout.stackHeight(
            of: item.blocks, width: contentWidth,
            uniformSpacing: list.itemSpacing, displayScale: displayScale)
        super.init(frame: .zero)
        backgroundColor = .clear

        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .fill
        stack.distribution = .fill
        stack.spacing = list.itemSpacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: contentIndent),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            bottom,
        ])
        for block in item.blocks {
            let made = AssistantMarkdownBlockViewFactory.make(
                block, width: contentWidth, displayScale: displayScale,
                interactiveText: interactiveText)
            stack.addArrangedSubview(made.view)
            made.view.heightAnchor.constraint(equalToConstant: made.height).isActive = true
        }

        switch item.marker {
        case .bullet:
            bullet.backgroundColor = list.markerColor
            bullet.layer.cornerRadius = list.bulletSize / 2
            bullet.isUserInteractionEnabled = false
            addSubview(bullet)
        case .ordered(let ordinal):
            orderedLabel.font = UIFont.monospacedDigitSystemFont(
                ofSize: list.bodySize, weight: .regular)
            orderedLabel.textColor = list.markerColor
            orderedLabel.textAlignment = .right
            orderedLabel.text = "\(ordinal)."
            addSubview(orderedLabel)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Textual aligns the marker's centre with the first text line's centre
        // (`HStack(alignment: .firstTextCenter)`). Line spacing only sits
        // between lines, so the first line is one font line box tall.
        let firstLineHeight = UIFont.systemFont(ofSize: list.bodySize).lineHeight
        let centerY = firstLineHeight / 2
        switch marker {
        case .bullet:
            bullet.frame = CGRect(
                x: list.bulletCenterX - list.bulletSize / 2,
                y: centerY - list.bulletSize / 2,
                width: list.bulletSize,
                height: list.bulletSize)
        case .ordered:
            let markerWidth = contentIndent - list.markerGap
            orderedLabel.frame = CGRect(
                x: 0,
                y: centerY - firstLineHeight / 2,
                width: markerWidth,
                height: firstLineHeight)
        }
    }
}

/// One quote block: a thin rule on the leading edge and the quoted blocks
/// inset by the product's 12pt padding. Nested quotes recurse through the same
/// factory and gain their own rule.
final class AssistantQuoteBlockView: UIView {
    private let quote: AssistantQuoteBlock
    private let bar = UIView()

    init(quote: AssistantQuoteBlock, width: CGFloat, displayScale: CGFloat,
         interactiveText: Bool = false) {
        self.quote = quote
        super.init(frame: .zero)
        backgroundColor = .clear

        bar.backgroundColor = quote.barColor ?? ChatTextUIColors.quoteBar
        bar.layer.cornerRadius = quote.barWidth / 2
        bar.isUserInteractionEnabled = false
        addSubview(bar)

        let contentWidth = max(0, width - quote.inset)
        let stack = UIStackView()
        stack.axis = .vertical
        stack.alignment = .fill
        stack.distribution = .fill
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let bottom = stack.bottomAnchor.constraint(equalTo: bottomAnchor)
        bottom.priority = .defaultHigh
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: quote.inset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            bottom,
        ])
        for (index, block) in quote.blocks.enumerated() {
            let made = AssistantMarkdownBlockViewFactory.make(
                block, width: contentWidth, displayScale: displayScale,
                interactiveText: interactiveText)
            stack.addArrangedSubview(made.view)
            made.view.heightAnchor.constraint(equalToConstant: made.height).isActive = true
            if index > 0 {
                stack.setCustomSpacing(
                    AssistantMarkdownTextLayout.spacing(
                        after: quote.blocks[index - 1], before: block),
                    after: stack.arrangedSubviews[index - 1])
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        bar.frame = CGRect(x: 0, y: 0, width: quote.barWidth, height: bounds.height)
    }
}

/// The fenced-code card: a 36pt language header, a hairline divider, and a
/// horizontally scrolling code body. Long lines never wrap, so the block's
/// height is the code's intrinsic line stack plus the card chrome.
final class AssistantCodeBlockView: UIView {
    private var codeBlock: AssistantCodeBlock
    private let displayScale: CGFloat
    private var textSize: CGSize
    private let header = UIView()
    private let languageLabel = UILabel()
    private let divider = UIView()
    private let scrollView = UIScrollView()
    private let codeView = AssistantMarkdownBlockTextView()
    private let copyIcon = UIImageView()
    private let expandIcon = UIImageView()
    private var highlightTask: Task<Void, Never>?
    /// True while a tokenize request is running. A second request would only
    /// queue behind the JavaScriptCore actor, so the card coalesces them and
    /// re-runs once with the latest source when the current request finishes.
    private var highlightInFlight = false
    private var highlightDirty = false
    /// The token stream currently painted, plus the source and character
    /// length it covers. A growing code block usually extends the token
    /// stream at its tail, so the next result can replace only the tail
    /// instead of rebuilding the whole attributed string.
    private var appliedTokens: [CodeHighlightToken] = []
    private var appliedTokenLength = 0
    private var highlightedSource = ""
    /// Bumped for every highlight request; an async result from an older
    /// request is dropped instead of overwriting the current text.
    private var highlightGeneration = 0
    private var copyResetWorkItem: DispatchWorkItem?

    init(codeBlock: AssistantCodeBlock, width: CGFloat, displayScale: CGFloat,
         textSize: CGSize? = nil) {
        self.codeBlock = codeBlock
        self.displayScale = displayScale
        self.textSize = textSize ?? AssistantMarkdownTextLayout.intrinsicSize(
            of: codeBlock.code, displayScale: displayScale)
        super.init(frame: .zero)
        backgroundColor = codeBlock.fillColor ?? ChatTextUIColors.codeCardFill
        layer.cornerRadius = codeBlock.cornerRadius
        layer.cornerCurve = .continuous
        clipsToBounds = true

        header.backgroundColor = .clear
        addSubview(header)

        divider.backgroundColor = codeBlock.borderColor
            ?? ChatTextUIColors.codeHeaderDivider
        addSubview(divider)

        if let titleFontName = codeBlock.titleFontName {
            // [E] `codeCard.title.typography` (code-title-r10 §1): 13 pt,
            // weight 400, lineHeight 20.8, `.caption` relative, JetBrains
            // Mono. The official 44 pt header centres the 20.8 pt line box.
            // SwiftUI's `.caption` is UIKit's `.caption1`; `UIFont.TextStyle`
            // has no `.caption` member.
            let size = UIFontMetrics(forTextStyle: .caption1)
                .scaledValue(for: codeBlock.titleFontSize)
            languageLabel.font = MarkdownFontFactory.font(
                name: titleFontName, size: size,
                weight: codeBlock.titleWeightValue)
        } else {
            languageLabel.font = UIFont.monospacedSystemFont(
                ofSize: codeBlock.titleFontSize, weight: codeBlock.titleWeight)
        }
        languageLabel.textColor = codeBlock.titleColor
            ?? ChatTextUIColors.codeHeaderLabel
        languageLabel.lineBreakMode = .byTruncatingTail
        updateLanguageLabel()
        header.addSubview(languageLabel)

        configureIcon(copyIcon, symbol: "document.on.document")
        configureIcon(expandIcon, symbol: "arrow.up.left.and.arrow.down.right")
        // The header copy control must be tappable. It used to be a decorative
        // image (`isUserInteractionEnabled = false`) with no gesture, so the
        // Code card had no working copy affordance.
        copyIcon.isUserInteractionEnabled = true
        copyIcon.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(copyCode)))
        copyIcon.isAccessibilityElement = true
        copyIcon.accessibilityTraits = .button
        copyIcon.accessibilityLabel = String(localized: "复制代码")
        // The expand control opens the official page-sheet reader. It used to
        // be a decorative image, so the ↗ looked live but did nothing.
        expandIcon.isUserInteractionEnabled = true
        expandIcon.addGestureRecognizer(
            UITapGestureRecognizer(target: self, action: #selector(expandCode)))
        expandIcon.isAccessibilityElement = true
        expandIcon.accessibilityTraits = .button
        expandIcon.accessibilityLabel = String(localized: "全屏查看")
        header.addSubview(copyIcon)
        header.addSubview(expandIcon)

        scrollView.backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.bounces = false
        scrollView.contentInsetAdjustmentBehavior = .never
        addSubview(scrollView)

        codeView.attributedText = codeBlock.code
        codeView.backgroundColor = .clear
        codeView.textContainer.widthTracksTextView = false
        scrollView.addSubview(codeView)
        startHighlighting()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Apply a new version of this code block in place and return the card's
    /// new height — the same number `AssistantMarkdownTextLayout.height(of:)`
    /// reports for the block, so the stack's constraint and the representable's
    /// sum stay one arithmetic.
    ///
    /// A growing block appends only the new tail to the text storage; the
    /// highlight pass then repaints from the first changed token. A rewritten
    /// block (a correction) reloads the whole body and resets the horizontal
    /// offset.
    @discardableResult
    func update(codeBlock: AssistantCodeBlock) -> CGFloat {
        let previousString = self.codeBlock.code.string
        let previousLanguage = self.codeBlock.language
        let previousLength = (previousString as NSString).length
        self.codeBlock = codeBlock
        let newString = codeBlock.code.string
        let newNSString = newString as NSString
        var appended = false
        // Appending only makes sense once this view holds exactly the old
        // text. The first update starts from an empty block: it must assign,
        // or the text never reaches the surface (the storage it would insert
        // into is not the one being laid out).
        if previousLength > 0,
           codeView.hasTextStorage,
           previousLength <= codeView.textStorage.length,
           newNSString.hasPrefix(previousString) {
            if codeBlock.code.length > 0,
               let baseAttributes = codeBlock.code.attributes(
                    at: 0, effectiveRange: nil) as? [NSAttributedString.Key: Any] {
                let tail = NSRange(
                    location: previousLength,
                    length: newNSString.length - previousLength)
                codeView.textStorage.insert(
                    NSAttributedString(string: newNSString.substring(with: tail),
                                       attributes: baseAttributes),
                    at: previousLength)
                appended = true
            }
        }
        if !appended {
            codeView.attributedText = codeBlock.code
            scrollView.setContentOffset(.zero, animated: false)
            appliedTokens = []
            appliedTokenLength = 0
            highlightedSource = ""
        }
        if previousLanguage != codeBlock.language {
            appliedTokens = []
            appliedTokenLength = 0
            highlightedSource = ""
            updateLanguageLabel()
        }
        textSize = AssistantMarkdownTextLayout.intrinsicSize(
            of: codeBlock.code, displayScale: displayScale)
        startHighlighting()
        setNeedsLayout()
        return AssistantMarkdownTextLayout.height(
            of: .code(codeBlock), width: max(bounds.width, 1),
            displayScale: displayScale)
    }

    private func updateLanguageLabel() {
        // [E] The title is the fence info string **as written** (no
        // lowercasing); a fence with no language shows the localised "Code"
        // (R19 code-card-highlighting.md).
        languageLabel.text = codeBlock.language?.isEmpty == false
            ? codeBlock.language
            : String(localized: "代码")
    }

    /// The legacy renderer gets syntax colours from Textual's view layer. The
    /// TextKit path has no `StructuredText` view, so it asks the same Prism
    /// tokenizer for the token stream and applies the same AA palette.
    ///
    /// Phase 1 keeps Prism as the token source: the tokenizer has no resumable
    /// state, so a partial restart point inside a multi-line string/comment
    /// cannot be proven without the grammar. The application of the stream is
    /// incremental (prefix tokens are kept, only the changed tail is painted).
    /// Phase 2 replaces this call with the official PegEngine's resumable
    /// session behind `CodeHighlightEngine`.
    private func startHighlighting() {
        highlightGeneration &+= 1
        let generation = highlightGeneration
        let source = codeBlock.code.string
        let language = codeBlock.language
        guard let language, !language.isEmpty else {
            // No language: the card shows the plain attributed code. The
            // prefix-append path already left exactly these characters in the
            // text view, so reloading would throw away the layout for nothing.
            if !codeView.hasTextStorage
                || codeView.textStorage.string != codeBlock.code.string {
                codeView.attributedText = codeBlock.code
            }
            appliedTokens = []
            appliedTokenLength = 0
            highlightedSource = ""
            highlightDirty = false
            return
        }
        // One tokenize at a time: the JavaScriptCore actor serializes calls, so
        // starting one per tick would only build a queue the screen never sees.
        guard !highlightInFlight else {
            highlightDirty = true
            return
        }
        highlightInFlight = true
        highlightTask = Task { @MainActor [weak self] in
            let tokens = await PrismCodeHighlightEngine().tokenize(
                source, language: language)
            guard let self else { return }
            self.highlightInFlight = false
            if !Task.isCancelled,
               generation == self.highlightGeneration,
               self.codeBlock.code.string == source,
               tokens.map(\.content).joined() == source {
                self.apply(tokens: tokens, base: self.codeBlock.code)
            }
            if self.highlightDirty {
                self.highlightDirty = false
                self.startHighlighting()
            }
        }
    }

    /// Paint `tokens` over `base`. When the previous stream is a prefix of the
    /// new one, only the tokens after the common prefix are rebuilt; a growing
    /// code block therefore touches O(new text) characters per tick.
    private func apply(tokens: [CodeHighlightToken], base: NSAttributedString) {
        guard base.length > 0,
              let baseAttributes = base.attributes(
                at: 0, effectiveRange: nil) as? [NSAttributedString.Key: Any] else {
            codeView.attributedText = base
            appliedTokens = []
            appliedTokenLength = 0
            highlightedSource = base.string
            return
        }
        var common = 0
        let limit = min(tokens.count, appliedTokens.count)
        while common < limit, tokens[common] == appliedTokens[common] { common += 1 }
        // The backing storage may not exist yet on a card that has never laid
        // out (simulator gate 42538286526); fall back to a whole-string
        // assignment in that case instead of materialising it from here.
        let storage = codeView.hasTextStorage ? codeView.textStorage : nil
        let canAppend = !appliedTokens.isEmpty
            && common == appliedTokens.count
            && storage != nil
            && appliedTokenLength <= storage!.length
        if canAppend, let storage {
            let tail = NSMutableAttributedString()
            for token in tokens[common...] {
                var attributes = baseAttributes
                if let color = Self.color(for: token.scope) {
                    attributes[.foregroundColor] = color
                }
                tail.append(NSAttributedString(
                    string: token.content, attributes: attributes))
            }
            let remaining = NSRange(
                location: appliedTokenLength,
                length: storage.length - appliedTokenLength)
            storage.replaceCharacters(in: remaining, with: tail)
            #if DEBUG
            CodePageBuildStats.highlightIncrementalApplies += 1
            #endif
        } else {
            codeView.attributedText = Self.highlighted(tokens: tokens, base: base)
        }
        appliedTokens = tokens
        appliedTokenLength = storage?.length ?? base.length
        highlightedSource = base.string
        #if DEBUG
        CodePageBuildStats.highlightApplies += 1
        #endif
    }

    private static func highlighted(tokens: [CodeHighlightToken],
                                    base: NSAttributedString) -> NSAttributedString {
        guard base.length > 0,
              let baseAttributes = base.attributes(
                at: 0, effectiveRange: nil) as? [NSAttributedString.Key: Any] else {
            return base
        }
        let result = NSMutableAttributedString()
        for token in tokens {
            var attributes = baseAttributes
            if let color = color(for: token.scope) {
                attributes[.foregroundColor] = color
            }
            // [E] The official tokenizer adds only a foreground colour per
            // token: no bold/italic font modifiers at all
            // (R19 code-card-highlighting.md).
            result.append(NSAttributedString(
                string: token.content, attributes: attributes))
        }
        return result
    }

    /// The official highlight.js theme mapping (R19 code-card-highlighting.md,
    /// switch table `0x104230070`). A token that is not listed keeps the base
    /// `#383A42` / `#ABB2BF`.
    private static func color(for scope: String) -> UIColor? {
        // `TokenType` is a non-failable raw-value struct; an unknown scope
        // simply reaches the switch's default and keeps the base ink.
        color(for: StructuredText.HighlighterTheme.TokenType(rawValue: scope))
    }

    private static func color(
        for type: StructuredText.HighlighterTheme.TokenType
    ) -> UIColor? {
        switch type {
        case .variable, .number:
            return CodePageTheme.uiColor(CodePageTheme.syntaxOrange)
        case .string, .regex, .attributeName, .attributeValue, .inserted:
            return CodePageTheme.uiColor(CodePageTheme.syntaxGreen)
        case .comment, .blockComment, .docComment:
            return CodePageTheme.uiColor(CodePageTheme.syntaxComment)
        case .keyword:
            return CodePageTheme.uiColor(CodePageTheme.syntaxKeyword)
        case .literal, .boolean:
            return CodePageTheme.uiColor(CodePageTheme.syntaxCyan)
        case .className, .builtin:
            return CodePageTheme.uiColor(CodePageTheme.syntaxYellow)
        case .function, .functionName, .functionDefinition,
             .symbol, .url, .selector:
            // Official hljs scopes `title.function`/`symbol`/`link` are blue.
            return CodePageTheme.uiColor(CodePageTheme.syntaxBlue)
        case .tag, .deleted:
            return CodePageTheme.uiColor(CodePageTheme.syntaxRed)
        case .property, .char, .punctuation, .operator:
            // Official `property`/`char`/punctuation keep the default ink.
            return nil
        default:
            return nil
        }
    }

    private func configureIcon(_ view: UIImageView, symbol: String) {
        view.image = cardIcon(symbol: symbol, fallback: symbol)
        // [E] The official header controls inherit the header's
        // `.foregroundStyle` (#7B7974 light / #97958D dark,
        // EVIDENCE/round19/code-card-highlighting.md:70), which is the same
        // ink the Code card already passes as `titleColor`. The Chat card
        // keeps its palette because it passes no title colour. Whether the
        // official `.borderless` control is re-tinted with the accent colour
        // is still [U].
        view.tintColor = codeBlock.titleColor ?? ChatTextUIColors.codeHeaderIcon
        // The 24 pt frame is the official control; the artwork inside it is
        // smaller (see `iconGlyphSize`), so it is centred rather than stretched.
        view.contentMode = .center
        view.isUserInteractionEnabled = false
    }

    /// Opens the official expanded-code page for the block's current text.
    /// The reader is a point-in-time snapshot; a block still streaming behind
    /// the sheet does not re-render until the sheet is reopened.
    @objc private func expandCode() {
        ExpandedCodeSheetPresenter.present(
            code: codeBlock.code.string,
            language: codeBlock.language,
            from: self)
    }

    /// Official `AnimatingHapticButton` copy control: writes the fenced code
    /// and fires the `.selection` feedback (`EVIDENCE/round19/motion.md` §P2).
    @objc private func copyCode() {
        guard codeBlock.code.length > 0 else { return }
        UIPasteboard.general.string = codeBlock.code.string
        UISelectionFeedbackGenerator().selectionChanged()

        // [E] The official control swaps `anthropicon.copy` for
        // `anthropicon.check`. The reset duration is UNKNOWN; AA keeps the
        // 2 s confirmation its Chat card already uses ([I]).
        copyIcon.image = cardIcon(symbol: "check", fallback: "checkmark")
        copyResetWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.copyIcon.image = self.cardIcon(
                symbol: "document.on.document", fallback: "document.on.document")
        }
        copyResetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: item)
    }

    /// Optical size for the legacy (Chat) card's Lucide/SF fallback only.
    /// The Code card draws the official Anthropicons at their preset extents
    /// in `officialCardIcon` (copy medium 16×16, expand large 18×18, check
    /// medium 15×10) inside the same 24 pt control.
    private static let iconGlyphSize: CGFloat = 19

    /// The Code card draws the official Anthropicons; the Chat card keeps its
    /// Lucide/SF palette (only the Code card passes a `titleColor`).
    private var usesOfficialAnthropicons: Bool { codeBlock.titleColor != nil }

    private func cardIcon(symbol: String, fallback: String) -> UIImage? {
        if usesOfficialAnthropicons, let official = Self.officialCardIcon(symbol: symbol) {
            return official
        }
        return iconImage(symbol: symbol, fallback: fallback)
    }

    /// Official card-control artwork: the actions closure `0x1017ba620` builds
    /// copy and check with `withSize(1)` (`.medium`) and keeps expand at the
    /// static `.large` size (`withSize` writes the size tag at `+0x10`;
    /// small/medium/large = 0/1/2). Extents from `DATA/anthropicon-map.tsv`:
    /// copy medium 16×16, check medium 15×10, expand large 18×18. The vector
    /// asset is rasterised into the artwork extent so the control keeps the
    /// official size.
    private static func officialCardIcon(symbol: String) -> UIImage? {
        let asset: String
        let extent: CGSize
        switch symbol {
        case "document.on.document":
            asset = "anthropicon.copy"
            extent = CGSize(width: 16, height: 16)
        case "arrow.up.left.and.arrow.down.right":
            asset = "anthropicon.expand"
            extent = CGSize(width: 18, height: 18)
        case "check":
            asset = "anthropicon.check"
            extent = CGSize(width: 15, height: 10)
        default:
            return nil
        }
        guard let image = UIImage(named: asset) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: extent, format: format).image { _ in
            let ratio = min(extent.width / max(1, image.size.width),
                            extent.height / max(1, image.size.height))
            let drawSize = CGSize(width: image.size.width * ratio,
                                  height: image.size.height * ratio)
            image.draw(in: CGRect(x: (extent.width - drawSize.width) / 2,
                                  y: (extent.height - drawSize.height) / 2,
                                  width: drawSize.width,
                                  height: drawSize.height))
        }
        return rendered.withRenderingMode(.alwaysTemplate)
    }

    private func iconImage(symbol: String, fallback: String) -> UIImage? {
        // The legacy card uses AppSymbol's Lucide assets, not SF Symbols.
        if let asset = AppSymbolAssets.names[symbol].flatMap({ UIImage(named: $0) }) {
            return Self.scaledTemplate(asset, side: Self.iconGlyphSize)
        }
        return UIImage(systemName: fallback,
                       withConfiguration: UIImage.SymbolConfiguration(
                           pointSize: Self.iconGlyphSize))?
            .withRenderingMode(.alwaysTemplate)
    }

    /// Rasterises a vector/template asset at the requested optical size so a
    /// `.center` image view cannot stretch it back to the 24 pt control.
    private static func scaledTemplate(_ image: UIImage, side: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.opaque = false
        let size = CGSize(width: side, height: side)
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            let ratio = min(size.width / max(1, image.size.width),
                            size.height / max(1, image.size.height))
            let drawSize = CGSize(width: image.size.width * ratio,
                                  height: image.size.height * ratio)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2,
                                  y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width,
                                  height: drawSize.height))
        }
        return rendered.withRenderingMode(.alwaysTemplate)
    }

    deinit {
        copyResetWorkItem?.cancel()
        highlightTask?.cancel()
    }

    #if DEBUG
    /// Gate probes: the streaming path must reuse this text view and see the
    /// appended body without recreating the card.
    var debugCodeView: AssistantMarkdownBlockTextView { codeView }
    var debugCodeText: String {
        codeView.hasTextStorage
            ? codeView.textStorage.string
            : (codeView.attributedText?.string ?? "")
    }
    #endif

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = traitCollection.displayScale > 0
            ? traitCollection.displayScale : displayScale
        let dividerHeight = 1 / scale
        let width = bounds.width
        let bodyY = codeBlock.headerHeight + dividerHeight
        let bodyHeight = max(0, bounds.height - bodyY)

        header.frame = CGRect(x: 0, y: 0, width: width,
                              height: codeBlock.headerHeight)
        divider.frame = CGRect(x: 0, y: codeBlock.headerHeight,
                               width: width, height: dividerHeight)
        scrollView.frame = CGRect(x: 0, y: bodyY, width: width, height: bodyHeight)

        // [E] R19 code-card-highlighting.md: header horizontal padding 16,
        // HStack spacing 16, two 24 pt Anthropicon controls (copy → expand),
        // trailing inset 16.
        let iconSize: CGFloat = 24
        let iconY = (codeBlock.headerHeight - iconSize) / 2
        let trailingInset: CGFloat = 16
        let actionsSpacing: CGFloat = 16
        expandIcon.frame = CGRect(x: width - trailingInset - iconSize,
                                  y: iconY, width: iconSize, height: iconSize)
        copyIcon.frame = CGRect(x: expandIcon.frame.minX - actionsSpacing - iconSize,
                                y: iconY, width: iconSize, height: iconSize)
        let labelWidth = max(0, copyIcon.frame.minX - actionsSpacing - 16)
        languageLabel.frame = CGRect(x: 16, y: 0,
                                     width: labelWidth,
                                     height: codeBlock.headerHeight)

        let textWidth = max(1, textSize.width + 1)
        codeView.frame = CGRect(x: codeBlock.contentPadding,
                                y: codeBlock.contentPadding,
                                width: textWidth,
                                height: textSize.height)
        codeView.textContainer.size = CGSize(
            width: textWidth, height: .greatestFiniteMagnitude)
        let contentWidth = max(width,
            codeBlock.contentPadding * 2 + textWidth)
        scrollView.contentSize = CGSize(width: contentWidth, height: bodyHeight)

        layer.borderWidth = 1 / scale
        layer.borderColor = (codeBlock.borderColor ?? ChatTextUIColors.codeCardBorder)
            .resolvedColor(with: traitCollection).cgColor
    }
}

/// The table block: the surface paints the chrome (header fill, row seams and
/// the outer border), and one selectable text view per non-empty cell paints
/// the cell's glyphs. The official transcript keeps a single painted surface
/// with no per-cell views and no character selection
/// (`EVIDENCE/UPSTREAM/part-aa-markdown-ui.md` Q3); selectable table text is a
/// product decision on top of that shape (pp 2026-11-21), so the glyphs move
/// into the same `AssistantMarkdownBlockTextView` the body uses.
final class AssistantTableBlockView: UIView {
    /// Identifies one cell's text view across streaming updates. Empty cells
    /// stay surface-only.
    private struct CellKey: Hashable {
        let row: Int
        let column: Int
    }

    private var table: AssistantTableBlock
    private let displayScale: CGFloat
    private let scrollView = UIScrollView()
    private let surface: AssistantTableSurfaceView
    /// The card's rounded frame. It lives outside the scroll view so the
    /// border stays put while the columns slide underneath (pp 2026-11-21).
    private let borderView = UIView()
    private var cellViews: [CellKey: AssistantMarkdownTextBlockView] = [:]

    init(table: AssistantTableBlock, width: CGFloat, displayScale: CGFloat) {
        self.table = table
        self.displayScale = displayScale
        self.surface = AssistantTableSurfaceView(table: table, displayScale: displayScale)
        super.init(frame: .zero)
        backgroundColor = .clear

        scrollView.backgroundColor = .clear
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = false
        scrollView.alwaysBounceVertical = false
        scrollView.bounces = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.layer.cornerCurve = .continuous
        scrollView.clipsToBounds = true
        addSubview(scrollView)
        scrollView.addSubview(surface)
        installCellViews()

        borderView.backgroundColor = .clear
        borderView.isUserInteractionEnabled = false
        borderView.layer.cornerCurve = .continuous
        addSubview(borderView)
        updateBorderAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Both the scroll view's rounded clip and the border follow the card,
        // not the row: a narrow table's header fill would otherwise keep a
        // square right corner poking through the rounded border.
        let cardWidth = min(bounds.width, table.totalWidth)
        scrollView.frame = CGRect(x: bounds.minX, y: bounds.minY,
                                  width: cardWidth, height: bounds.height)
        surface.frame = CGRect(origin: .zero,
                               size: CGSize(width: table.totalWidth,
                                            height: table.totalHeight))
        scrollView.contentSize = surface.frame.size
        for (key, view) in cellViews {
            view.frame = textRect(row: key.row, column: key.column)
        }
        updateBorderAppearance()
    }

    /// The frame follows the card, never the horizontal scroll offset.
    private func updateBorderAppearance() {
        let scale = max(traitCollection.displayScale, 1)
        let line = 1 / scale
        // A narrow table's card hugs its content; a wide one spans the row and
        // scrolls inside. The surface (header fill, row seams) is drawn at
        // `table.totalWidth`, so a full-width border would leave an unpainted
        // band to the right of a narrow table.
        let cardWidth = min(bounds.width, table.totalWidth)
        borderView.frame = CGRect(x: bounds.minX, y: bounds.minY,
                                  width: cardWidth, height: bounds.height)
            .insetBy(dx: line / 2, dy: line / 2)
        borderView.layer.cornerRadius = max(0, table.cornerRadius - line / 2)
        borderView.layer.borderWidth = line
        borderView.layer.borderColor = (table.borderColor
            ?? ChatTextUIColors.tableLine)
            .resolvedColor(with: traitCollection).cgColor
        scrollView.layer.cornerRadius = table.cornerRadius
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            updateBorderAppearance()
        }
    }

    // MARK: - Cell text views

    /// One selectable text view per non-empty cell, added to the surface so it
    /// scrolls with the table. The cell text uses the same TextKit stack as
    /// the body, which is what supplies selection, handles and the copy menu.
    private func installCellViews() {
        var views: [CellKey: AssistantMarkdownTextBlockView] = [:]
        for row in table.rows.indices {
            for column in table.rows[row].indices {
                let string = table.rows[row][column]
                guard string.length > 0 else { continue }
                let key = CellKey(row: row, column: column)
                views[key] = makeCellView(for: string, at: key)
            }
        }
        cellViews = views
        for view in views.values { surface.addSubview(view) }
    }

    private func makeCellView(for string: NSAttributedString,
                              at key: CellKey) -> AssistantMarkdownTextBlockView {
        let view = AssistantMarkdownTextBlockView(interactive: true)
        // The surface already exposes one accessibility element per cell;
        // hiding this subtree keeps VoiceOver from reading each cell twice.
        view.accessibilityElementsHidden = true
        view.textView.tintColor = CodePageTheme.selectionTintUIColor
        // The cell sits inside the table's horizontal scroll view; selection
        // must not relax that clip and paint hidden columns outside the card.
        view.textView.keepsScrollViewClipping = true
        view.textView.attributedText = string
        let rect = textRect(row: key.row, column: key.column)
        view.textView.prepareLayout(width: rect.width)
        view.frame = rect
        return view
    }

    private func textRect(row: Int, column: Int) -> CGRect {
        guard table.rowHeights.indices.contains(row),
              table.columnWidths.indices.contains(column) else { return .zero }
        let x = table.columnWidths.prefix(column).reduce(0, +)
        let y = table.rowHeights.prefix(row).reduce(0, +)
        return CGRect(x: x, y: y,
                      width: table.columnWidths[column],
                      height: table.rowHeights[row])
            .insetBy(dx: table.cellPaddingHorizontal,
                     dy: table.cellPaddingVertical)
    }

    /// Apply a streamed table revision. Cell views survive while the column
    /// widths do; only cells whose text changed get a new attributed string.
    /// Streaming a table otherwise rebuilt one TextKit view per cell on every
    /// delta.
    @discardableResult
    func update(table newTable: AssistantTableBlock) -> CGFloat {
        let gridKept = columnMetricsMatch(table, newTable)
        table = newTable
        surface.update(table: newTable)
        updateBorderAppearance()
        if gridKept {
            updateCellViews()
        } else {
            rebuildCellViews()
        }
        setNeedsLayout()
        // Match the document's stored height (the `.table` case in
        // `AssistantMarkdownTextLayout.height`, which rounds up).
        return AssistantMarkdownTextLayout.tableHeight(
            of: newTable, displayScale: displayScale)
    }

    private func columnMetricsMatch(_ lhs: AssistantTableBlock,
                                    _ rhs: AssistantTableBlock) -> Bool {
        guard lhs.columnWidths.count == rhs.columnWidths.count,
              lhs.cellPaddingHorizontal == rhs.cellPaddingHorizontal,
              lhs.cellPaddingVertical == rhs.cellPaddingVertical else {
            return false
        }
        for (old, new) in zip(lhs.columnWidths, rhs.columnWidths)
        where abs(old - new) > 0.5 {
            return false
        }
        return true
    }

    private func updateCellViews() {
        var updated: [CellKey: AssistantMarkdownTextBlockView] = [:]
        for row in table.rows.indices {
            for column in table.rows[row].indices {
                let string = table.rows[row][column]
                guard string.length > 0 else { continue }
                let key = CellKey(row: row, column: column)
                let rect = textRect(row: row, column: column)
                if let view = cellViews[key] {
                    if !(view.textView.attributedText?.isEqual(to: string) ?? false) {
                        view.textView.attributedText = string
                        view.textView.prepareLayout(width: rect.width)
                    }
                    view.frame = rect
                    updated[key] = view
                } else {
                    let view = makeCellView(for: string, at: key)
                    view.frame = rect
                    surface.addSubview(view)
                    updated[key] = view
                }
            }
        }
        for (key, view) in cellViews where updated[key] == nil {
            view.removeFromSuperview()
        }
        cellViews = updated
    }

    private func rebuildCellViews() {
        for view in cellViews.values { view.removeFromSuperview() }
        cellViews = [:]
        installCellViews()
        for (key, view) in cellViews {
            view.frame = textRect(row: key.row, column: key.column)
        }
    }

    #if DEBUG
    var debugCellElementCount: Int { surface.debugCellElementCount }
    var debugSurfaceSubviewCount: Int { surface.subviews.count }
    /// The fixed card frame's width and the content width it must hug when
    /// the table is narrower than the row.
    var debugCardWidth: CGFloat { borderView.frame.width }
    var debugTableWidth: CGFloat { table.totalWidth }
    var debugTableHeight: CGFloat { table.totalHeight }
    var debugCellLabelCount: Int {
        var count = 0
        func walk(_ view: UIView) {
            if view is UILabel { count += 1 }
            view.subviews.forEach(walk)
        }
        walk(self)
        return count
    }
    /// Cell text views that actually carry the selectable interaction. The M3
    /// gate asserts this equals the non-empty cell count.
    var debugSelectableCellCount: Int {
        cellViews.values.filter { $0.textView.debugHasTextInteraction }.count
    }
    /// One entry per non-empty cell; the gate compares the selectable count
    /// against this instead of the surface's subview count.
    var debugNonEmptyCellCount: Int { cellViews.count }
    /// Cell text views in (row, column) order. The streaming gate compares
    /// this across two revisions to prove the views were reused, not rebuilt.
    var debugCellViewIdentifiers: [ObjectIdentifier] {
        cellViews.keys
            .sorted { ($0.row, $0.column) < ($1.row, $1.column) }
            .compactMap { key in cellViews[key].map(ObjectIdentifier.init) }
    }
    var debugCellFrameMismatchCount: Int {
        cellViews.reduce(0) { count, entry in
            let expected = textRect(row: entry.key.row, column: entry.key.column)
            let actual = entry.value.frame
            let matches = abs(actual.origin.x - expected.origin.x) <= 0.5
                && abs(actual.origin.y - expected.origin.y) <= 0.5
                && abs(actual.size.width - expected.size.width) <= 0.5
                && abs(actual.size.height - expected.size.height) <= 0.5
            return count + (matches ? 0 : 1)
        }
    }
    #endif
}

/// Draws the official inline-code chips behind their runs.
///
/// Evidence: `EVIDENCE/round19/typography-inline.md` §3 — radius 6.4,
/// horizontal padding 4/side, fill grey 0.043 @5% (light) / white @7.5%
/// (dark), stroke (0.118,0.118,0.114)@15% (light) /
/// (0.882,0.878,0.851)@15% (dark), width 1/displayScale.
///
/// R22 corrected the vertical geometry
/// (`EVIDENCE/round22/official-inline-chip.md` §Q2): the official chip is
/// anchored to the **baseline**, not centered on the line fragment, and is
/// clamped to the fragment with a 1 pt correction on each side. The chip is
/// decoration only — none of these attributes changes the attributed string's
/// line layout, so a chipped run keeps exactly the height
/// `AssistantMarkdownTextLayout.height(of:)` measures.
@MainActor
enum AssistantInlineCodeChipRenderer {
    static func containsChip(_ attributed: NSAttributedString) -> Bool {
        guard attributed.length > 0 else { return false }
        var found = false
        attributed.enumerateAttribute(
            .assistantInlineCodeChip,
            in: NSRange(location: 0, length: attributed.length),
            options: []) { value, _, stop in
            if (value as? NSNumber)?.boolValue == true {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// Text-view path: reuse the view's own TextKit 2 layout, so the chip
    /// rectangles are the exact fragments the glyphs were drawn in.
    static func drawChips(in attributed: NSAttributedString,
                          layoutManager: NSTextLayoutManager,
                          origin: CGPoint,
                          traitCollection: UITraitCollection) {
        guard attributed.length > 0,
              let content = layoutManager.textContentManager else { return }
        // The draw pass must see every fragment the text itself will draw; the
        // view may still be waiting for a layout invalidation.
        layoutManager.ensureLayout(for: layoutManager.documentRange)
        let scale = traitCollection.displayScale > 0
            ? traitCollection.displayScale : 1
        let lineWidth = 1 / max(scale, 1)
        // Collect every chip segment first: a code span can be split into
        // several attribute ranges *and* several text segments, and drawing
        // each one with its own 4 pt padding paints the overlaps twice (the
        // darker band reported in R22 screenshot-measurements.md).
        var pieces: [ChipPiece] = []
        for range in chipRanges(in: attributed) {
            guard let font = attributed.attribute(
                    .font, at: range.location, effectiveRange: nil) as? UIFont,
                  let start = content.location(
                    content.documentRange.location, offsetBy: range.location),
                  let end = content.location(start, offsetBy: range.length),
                  end.compare(start) != .orderedSame else { continue }
            // The initializer is failable in the iOS 26 SDK; the annotation
            // keeps the non-failable SDKs compiling too.
            let textRange: NSTextRange? = NSTextRange(location: start, end: end)
            guard let textRange else { continue }

            let style = chipStyle(in: attributed, at: range.location,
                                  traitCollection: traitCollection)
            // Official chip geometry is baseline-anchored, not centered on the
            // line fragment: `top = max(fragment.minY, baseline − ascent − 1)`,
            // `bottom = min(fragment.maxY, baseline + descent + 1)`
            // (EVIDENCE/round22/official-inline-chip.md §Q2).
            layoutManager.enumerateTextSegments(
                in: textRange, type: .standard, options: []
            ) { _, frame, baseline, _ in
                // `enumerateTextSegments` reports the baseline relative to
                // this line fragment, not to the container: line 1 starts at 0
                // so it looked correct, while every wrapped line's chip was
                // painted at the top of the view (behind line 1's text). Add
                // the fragment origin to get the absolute baseline.
                pieces.append(ChipPiece(
                    frame: frame.offsetBy(dx: origin.x, dy: origin.y),
                    baseline: baseline + frame.minY, font: font, style: style))
                return true
            }
        }
        drawPieces(pieces, lineWidth: lineWidth)
    }

    private struct ChipStyle {
        let fill: UIColor
        let stroke: UIColor
        let cornerRadius: CGFloat
        let horizontalPadding: CGFloat
        let verticalPadding: CGFloat
    }

    private static func chipStyle(in attributed: NSAttributedString,
                                  at location: Int,
                                  traitCollection: UITraitCollection) -> ChipStyle {
        func number(_ key: NSAttributedString.Key, fallback: CGFloat) -> CGFloat {
            guard let value = attributed.attribute(
                    key, at: location, effectiveRange: nil) as? NSNumber else {
                return fallback
            }
            return CGFloat(value.doubleValue)
        }
        let fill = (attributed.attribute(
            .assistantInlineCodeChipFill, at: location,
            effectiveRange: nil) as? UIColor)
            ?? CodePageTheme.inlineCodeChipFillUIColor
        let stroke = (attributed.attribute(
            .assistantInlineCodeChipStroke, at: location,
            effectiveRange: nil) as? UIColor)
            ?? CodePageTheme.inlineCodeChipStrokeUIColor
        return ChipStyle(
            fill: fill.resolvedColor(with: traitCollection),
            stroke: stroke.resolvedColor(with: traitCollection),
            cornerRadius: number(.assistantInlineCodeChipCornerRadius,
                                 fallback: CodePageTheme.inlineCodeChipCornerRadius),
            horizontalPadding: number(.assistantInlineCodeChipHorizontalPadding,
                                      fallback: CodePageTheme.inlineCodeChipHorizontalPadding),
            verticalPadding: number(.assistantInlineCodeChipVerticalPadding,
                                    fallback: CodePageTheme.inlineCodeChipVerticalPadding))
    }

    /// Maximal runs carrying the chip marker. Adjacent runs with different
    /// colours/weights merge, so a bold inline-code run does not show a seam.
    private static func chipRanges(in attributed: NSAttributedString) -> [NSRange] {
        var ranges: [NSRange] = []
        attributed.enumerateAttribute(
            .assistantInlineCodeChip,
            in: NSRange(location: 0, length: attributed.length),
            options: []) { value, range, _ in
            guard (value as? NSNumber)?.boolValue == true else { return }
            if let last = ranges.last,
               last.location + last.length == range.location {
                ranges[ranges.count - 1].length += range.length
            } else {
                ranges.append(range)
            }
        }
        return ranges
    }

    private struct ChipPiece {
        var frame: CGRect
        let baseline: CGFloat
        let font: UIFont
        let style: ChipStyle
    }

    /// Merge adjacent pieces that share a baseline before drawing.
    ///
    /// The official renderer synthesises one rounded outline per run
    /// (EVIDENCE/round22/official-inline-chip.md §Q3). A code span can arrive
    /// as several attribute ranges *and* several text segments; drawing each
    /// piece with its own 4 pt padding fills the overlap twice and leaves a
    /// visible seam inside the chip.
    private static func drawPieces(_ pieces: [ChipPiece], lineWidth: CGFloat) {
        let sorted = pieces.sorted { a, b in
            if abs(a.baseline - b.baseline) < 0.5 {
                return a.frame.minX < b.frame.minX
            }
            return a.baseline < b.baseline
        }
        var current: ChipPiece?
        for piece in sorted {
            if var merged = current,
               abs(merged.baseline - piece.baseline) < 0.5,
               piece.frame.minX - merged.frame.maxX <= 0.5 {
                merged.frame = merged.frame.union(piece.frame)
                current = merged
            } else {
                if let done = current {
                    drawChip(frame: done.frame, baseline: done.baseline,
                             font: done.font, style: done.style,
                             lineWidth: lineWidth)
                }
                current = piece
            }
        }
        if let done = current {
            drawChip(frame: done.frame, baseline: done.baseline,
                     font: done.font, style: done.style,
                     lineWidth: lineWidth)
        }
    }

    private static func drawChip(frame: CGRect,
                                 baseline: CGFloat,
                                 font: UIFont,
                                 style: ChipStyle,
                                 lineWidth: CGFloat) {
        guard frame.width > 0, frame.height > 0 else { return }
        // [E] R22 official-inline-chip.md §Q2 — baseline-anchored and clamped
        // to the line fragment, with a 1 pt correction on each side:
        //   top    = max(fragment.minY, baseline − ascent − 1)
        //   bottom = min(fragment.maxY, baseline + descent + 1)
        let ascent = font.ascender
        let descent = -font.descender
        var top = max(frame.minY, baseline - ascent - 1)
        var bottom = min(frame.maxY, baseline + descent + 1)
        if bottom <= top {
            top = baseline - ascent
            bottom = baseline + descent
        }
        let height = max(1, bottom - top)
        // No clamp at x = 0: the overlay that hosts this pass is 4 pt wider
        // than the text view on each side, so a line-leading chip keeps its
        // rounded cap and padding (the official renderer does the same by
        // drawing outside the text layout).
        let x = frame.minX - style.horizontalPadding
        let width = frame.width + style.horizontalPadding * 2
        guard width > 0 else { return }
        let rect = CGRect(x: x, y: top, width: width, height: height)
        guard rect.width > 0, rect.height > 0 else { return }
        // Official `ChipCorners.heightShare(0.25)`: the corner is a quarter
        // of the chip height, not the fixed 6.4 pt the Code page uses.
        // Measured on the official capture: 14 px radius over a 54 px chip
        // (3x). A fixed 6.4 pt made our caps visibly rounder than the
        // reference.
        let radius = rect.height * 0.25
        style.fill.setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: radius).fill()
        let inset = lineWidth / 2
        let strokeRect = rect.insetBy(dx: inset, dy: inset)
        guard strokeRect.width > 0, strokeRect.height > 0 else { return }
        style.stroke.setStroke()
        let path = UIBezierPath(roundedRect: strokeRect,
                                cornerRadius: max(0, radius - inset))
        path.lineWidth = lineWidth
        path.stroke()
    }
}

/// Draws the header fill, row seams and the outer border in one pass. Height
/// still comes from `AssistantMarkdownTextLayout.tableMetrics` (TextKit 2);
/// cell glyphs are painted by the per-cell text views above this surface.
private final class AssistantTableSurfaceView: UIView {
    private var table: AssistantTableBlock
    private let displayScale: CGFloat
    private var columnOrigins: [CGFloat]
    private var rowOrigins: [CGFloat]

    init(table: AssistantTableBlock, displayScale: CGFloat) {
        self.table = table
        self.displayScale = displayScale
        self.columnOrigins = Self.origins(for: table.columnWidths)
        self.rowOrigins = Self.origins(for: table.rowHeights)
        super.init(frame: .zero)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isAccessibilityElement = false
        accessibilityElements = makeAccessibilityElements()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func origins(for lengths: [CGFloat]) -> [CGFloat] {
        var origin: CGFloat = 0
        return lengths.map { length in
            defer { origin += length }
            return origin
        }
    }

    /// The chrome follows the table's new geometry; the cell text views
    /// belong to `AssistantTableBlockView`.
    func update(table newTable: AssistantTableBlock) {
        table = newTable
        columnOrigins = Self.origins(for: newTable.columnWidths)
        rowOrigins = Self.origins(for: newTable.rowHeights)
        accessibilityElements = makeAccessibilityElements()
        setNeedsDisplay()
    }

    private func cellBounds(row: Int, column: Int) -> CGRect {
        guard table.rowHeights.indices.contains(row),
              table.columnWidths.indices.contains(column) else { return .zero }
        return CGRect(x: columnOrigins[column], y: rowOrigins[row],
                      width: table.columnWidths[column],
                      height: table.rowHeights[row])
    }

    /// Cell elements are reused by (row, column): a streaming table replaces
    /// its `accessibilityElements` on every revision, and fresh objects would
    /// drop VoiceOver's focus mid-sentence.
    private var cellElements: [String: AssistantTableCellAccessibilityElement] = [:]

    private func makeAccessibilityElements() -> [Any] {
        var elements: [Any] = []
        var updated: [String: AssistantTableCellAccessibilityElement] = [:]
        for row in table.rows.indices {
            for column in table.rows[row].indices {
                let text = table.rows[row][column].string
                guard !text.isEmpty else { continue }
                let key = "\(row):\(column)"
                let frame = cellBounds(row: row, column: column)
                let element = cellElements[key]
                    ?? AssistantTableCellAccessibilityElement(
                        container: self, row: row, column: column,
                        label: text, frame: frame)
                element.update(label: text, frame: frame)
                updated[key] = element
                elements.append(element)
            }
        }
        cellElements = updated
        return elements
    }

    #if DEBUG
    var debugCellElementCount: Int { accessibilityElements?.count ?? 0 }
    #endif

    override func draw(_ rect: CGRect) {
        guard !table.rowHeights.isEmpty, !table.columnWidths.isEmpty else { return }
        let scale = traitCollection.displayScale > 0
            ? traitCollection.displayScale : displayScale
        let line = 1 / max(scale, 1)

        // The card's rounded clip and outer border belong to the fixed
        // `borderView`/scroll view at the block level; this surface scrolls
        // inside and only paints the header fill and row seams.

        // [E] R19 `typography-inline.md` §5 — header fill white / #1A1A19,
        // row seams and the outer border grey 0.043 @10% / white @10%, all
        // hairlines. No zebra fill and no vertical column rules (EVIDENCE-
        // negative in the official draw pass).
        let headerFill = (table.headerFillColor
            ?? ChatTextUIColors.tableHeaderFill)
            .resolvedColor(with: traitCollection)
        let lineColor = (table.borderColor ?? ChatTextUIColors.tableLine)
            .resolvedColor(with: traitCollection)

        headerFill.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: bounds.width,
                          height: table.rowHeights[0]))

        lineColor.setFill()
        for row in 1..<table.rowHeights.count {
            // Centre the hairline on the row boundary, the official shape
            // (`rowTop[i] - lineWidth / 2`).
            let y = rowOrigins[row] - line / 2
            UIRectFill(CGRect(x: 0, y: y, width: bounds.width, height: line))
        }

        // Cell glyphs are painted by the per-cell text views above this
        // surface; only the header fill and row seams stay in this pass.
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection) {
            setNeedsDisplay()
        }
    }
}

private final class AssistantTableCellAccessibilityElement: UIAccessibilityElement {
    let row: Int
    let column: Int

    init(container: UIView, row: Int, column: Int, label: String, frame: CGRect) {
        self.row = row
        self.column = column
        super.init(accessibilityContainer: container)
        update(label: label, frame: frame)
    }

    /// Refresh in place so a streaming table keeps VoiceOver's focus.
    func update(label: String, frame: CGRect) {
        accessibilityLabel = label
        accessibilityTraits = .staticText
        accessibilityFrameInContainerSpace = frame
    }
}
#endif
