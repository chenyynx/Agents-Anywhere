import Foundation

// MARK: - Pure markdown editing core

/// The `(text, selection) -> Replacement` transformations behind the Wiki
/// editor toolbar, the `[[` completion panel and the Return-key handler.
///
/// Every range is a UTF-16 `NSRange` — the unit `UITextView` reports — so
/// Chinese, emoji and other surrogate pairs keep their offsets. Nothing here
/// touches UIKit: the file lives in `ClientCore` and runs in the macOS tests.
nonisolated enum WikiMarkdownEditing {
    /// The document after an edit and the selection/ caret to apply to it.
    struct Replacement: Equatable, Sendable {
        let text: String
        let selection: NSRange
    }

    /// An unfinished `[[query` link, from the first `[` through the caret.
    struct LinkContext: Equatable, Sendable {
        let range: NSRange
        let query: String
    }

    // MARK: Inline wrapping

    /// Wraps the selection in `marker`, or removes the marker pair when the
    /// selection already sits inside one (so a second toolbar tap cancels).
    /// With a caret it inserts an empty pair and leaves the caret between the
    /// halves; a caret already between a pair removes it.
    static func wrap(_ text: String, selection: NSRange, marker: String) -> Replacement {
        let ns = text as NSString
        let sel = clamped(selection, in: ns)
        let markerLength = (marker as NSString).length
        guard markerLength > 0 else {
            return Replacement(text: text, selection: sel)
        }

        if sel.length > 0 {
            let selected = ns.substring(with: sel)

            // The selection is the inner text of an existing pair, e.g. the
            // selection the first wrap just produced.
            let hasOuterPair = sel.location >= markerLength
                && ns.substring(with: NSRange(location: sel.location - markerLength, length: markerLength)) == marker
                && NSMaxRange(sel) + markerLength <= ns.length
                && ns.substring(with: NSRange(location: NSMaxRange(sel), length: markerLength)) == marker
            if hasOuterPair {
                let outer = NSRange(location: sel.location - markerLength, length: sel.length + markerLength * 2)
                return Replacement(
                    text: ns.replacingCharacters(in: outer, with: selected),
                    selection: NSRange(location: sel.location - markerLength, length: sel.length)
                )
            }

            // The selection was drawn around the markers themselves.
            let hasInnerPair = sel.length >= markerLength * 2
                && selected.hasPrefix(marker)
                && selected.hasSuffix(marker)
            if hasInnerPair {
                let innerLength = sel.length - markerLength * 2
                let inner = (selected as NSString).substring(
                    with: NSRange(location: markerLength, length: innerLength)
                )
                return Replacement(
                    text: ns.replacingCharacters(in: sel, with: inner),
                    selection: NSRange(location: sel.location, length: innerLength)
                )
            }

            return Replacement(
                text: ns.replacingCharacters(in: sel, with: marker + selected + marker),
                selection: NSRange(location: sel.location + markerLength, length: sel.length)
            )
        }

        let location = sel.location
        let hasLeftMarker = location >= markerLength
            && ns.substring(with: NSRange(location: location - markerLength, length: markerLength)) == marker
        let hasRightMarker = location + markerLength <= ns.length
            && ns.substring(with: NSRange(location: location, length: markerLength)) == marker
        if hasLeftMarker && hasRightMarker {
            let pair = NSRange(location: location - markerLength, length: markerLength * 2)
            return Replacement(
                text: ns.replacingCharacters(in: pair, with: ""),
                selection: NSRange(location: location - markerLength, length: 0)
            )
        }
        return Replacement(
            text: ns.replacingCharacters(in: sel, with: marker + marker),
            selection: NSRange(location: location + markerLength, length: 0)
        )
    }

    // MARK: Line prefixes

    /// Adds, replaces or removes a `#` heading prefix on every line the
    /// selection touches. Pressing the same level again removes it.
    static func toggleHeading(_ text: String, selection: NSRange, level: Int) -> Replacement {
        guard (1...6).contains(level) else {
            return unchanged(text, selection: selection)
        }
        let marker = String(repeating: "#", count: level) + " "
        return rewritingLines(text, selection: selection) { content, _ in
            guard let existing = headingPrefixLength(content) else {
                return PrefixChange(remove: 0, insert: marker)
            }
            if content.substring(to: existing) == marker {
                return PrefixChange(remove: existing, insert: "")
            }
            return PrefixChange(remove: existing, insert: marker)
        }
    }

    /// Toggles `- ` on each selected line. An ordered marker is converted to a
    /// bullet; an existing bullet (any of `- `, `* `, `+ `) is removed.
    static func toggleBulletList(_ text: String, selection: NSRange) -> Replacement {
        rewritingLines(text, selection: selection) { content, _ in
            if let ordered = orderedPrefix(content) {
                return PrefixChange(remove: ordered.length, insert: "- ")
            }
            if let bullet = bulletPrefixLength(content) {
                return PrefixChange(remove: bullet, insert: "")
            }
            return PrefixChange(remove: 0, insert: "- ")
        }
    }

    /// Numbers the selected lines `1.`, `2.`, … in order. A selection whose
    /// lines are all numbered already toggles the markers off instead.
    static func toggleNumberedList(_ text: String, selection: NSRange) -> Replacement {
        let ns = text as NSString
        let sel = clamped(selection, in: ns)
        let slices = lineSlices(in: ns)
        let affected = affectedLines(selection: sel, slices: slices)
        let contents = affected.map { index -> NSString in
            let slice = slices[index]
            return ns.substring(
                with: NSRange(location: slice.start, length: slice.contentEnd - slice.start)
            ) as NSString
        }
        let allNumbered = !contents.isEmpty && contents.allSatisfy { orderedPrefix($0) != nil }

        return rewritingLines(text, selection: sel) { content, ordinal in
            if allNumbered {
                let existing = orderedPrefix(content)?.length ?? 0
                return PrefixChange(remove: existing, insert: "")
            }
            let next = "\(ordinal + 1). "
            if let ordered = orderedPrefix(content) {
                return PrefixChange(remove: ordered.length, insert: next)
            }
            if let bullet = bulletPrefixLength(content) {
                return PrefixChange(remove: bullet, insert: next)
            }
            return PrefixChange(remove: 0, insert: next)
        }
    }

    /// Toggles a `> ` quote prefix on each selected line.
    static func toggleQuote(_ text: String, selection: NSRange) -> Replacement {
        rewritingLines(text, selection: selection) { content, _ in
            if let quote = quotePrefixLength(content) {
                return PrefixChange(remove: quote, insert: "")
            }
            return PrefixChange(remove: 0, insert: "> ")
        }
    }

    // MARK: Code block

    /// Wraps the selection in a ``` fence, each fence on its own line, and
    /// keeps the selection on the code. With a caret it inserts an empty block
    /// and puts the caret on the blank line between the fences.
    static func insertCodeBlock(_ text: String, selection: NSRange) -> Replacement {
        let ns = text as NSString
        let sel = clamped(selection, in: ns)
        let slices = lineSlices(in: ns)
        let line = slices[lineIndex(containing: sel.location, slices: slices)]
        let prefixNewline = sel.location == line.start ? "" : "\n"
        let atLineEnd = NSMaxRange(sel) >= ns.length
            || isLineBreak(ns.character(at: NSMaxRange(sel)))
        let suffixNewline = atLineEnd ? "" : "\n"

        if sel.length == 0 {
            let insertion = prefixNewline + "```\n\n```" + suffixNewline
            let caret = sel.location + (prefixNewline as NSString).length + 4
            return Replacement(
                text: ns.replacingCharacters(in: sel, with: insertion),
                selection: NSRange(location: caret, length: 0)
            )
        }

        let body = ns.substring(with: sel)
        let closingSeparator = (body.hasSuffix("\n") || body.hasSuffix("\r")) ? "" : "\n"
        let insertion = prefixNewline + "```\n" + body + closingSeparator + "```" + suffixNewline
        let bodyStart = sel.location + (prefixNewline as NSString).length + 4
        return Replacement(
            text: ns.replacingCharacters(in: sel, with: insertion),
            selection: NSRange(location: bodyStart, length: sel.length)
        )
    }

    // MARK: Return key

    /// Continuation for a Return typed at the end of a list or quote line.
    /// `nil` means the text view should insert its own newline. On an empty
    /// item the marker is removed instead, which exits the list or quote.
    static func newlineReplacement(_ text: String, selection: NSRange) -> Replacement? {
        let ns = text as NSString
        let sel = clamped(selection, in: ns)
        guard sel.length == 0 else { return nil }

        let slices = lineSlices(in: ns)
        let line = slices[lineIndex(containing: sel.location, slices: slices)]
        guard sel.location == line.contentEnd else { return nil }

        let content = ns.substring(
            with: NSRange(location: line.start, length: line.contentEnd - line.start)
        ) as NSString

        let prefix: (length: Int, continuation: String)
        if let quote = quotePrefixLength(content) {
            prefix = (quote, "> ")
        } else if let bullet = bulletPrefixLength(content) {
            prefix = (bullet, content.substring(with: NSRange(location: 0, length: bullet)))
        } else if let ordered = orderedPrefix(content) {
            prefix = (ordered.length, "\(ordered.number + 1). ")
        } else {
            return nil
        }

        let rest = content.substring(from: prefix.length).trimmingCharacters(in: .whitespaces)
        if rest.isEmpty {
            // Empty item: drop the marker (and any trailing spaces). The line's
            // own break already puts the caret on a fresh line; adding another
            // one would leave two blank lines behind.
            let contentRange = NSRange(location: line.start, length: line.contentEnd - line.start)
            return Replacement(
                text: ns.replacingCharacters(in: contentRange, with: ""),
                selection: NSRange(location: line.start, length: 0)
            )
        }

        let insertion = "\n" + prefix.continuation
        return Replacement(
            text: ns.replacingCharacters(in: sel, with: insertion),
            selection: NSRange(location: sel.location + (insertion as NSString).length, length: 0)
        )
    }

    // MARK: Link completion

    /// Finds an unfinished `[[query` ending at the caret. Fenced code and
    /// inline code are ignored, and the scan stops at `]]`, `|`, `#` or the
    /// line start so completion never rewrites finished syntax.
    static func linkContext(in text: String, cursor: Int) -> LinkContext? {
        let ns = text as NSString
        let position = min(max(cursor, 0), ns.length)
        guard !isInsideFence(position, in: ns) else { return nil }

        let slices = lineSlices(in: ns)
        let line = slices[lineIndex(containing: position, slices: slices)]
        let lineText = ns.substring(with: NSRange(location: line.start, length: line.end - line.start)) as NSString
        let local = position - line.start
        let codeRanges = inlineCodeRanges(in: lineText)
        if codeRanges.contains(where: { $0.location < local && local < NSMaxRange($0) }) {
            return nil
        }

        var index = position - 1
        while index >= line.start {
            let value = ns.character(at: index)
            if value == ascii("|") || value == ascii("#") {
                return nil
            }
            if value == ascii("]"), index > line.start, ns.character(at: index - 1) == ascii("]") {
                return nil
            }
            if value == ascii("["), index > line.start, ns.character(at: index - 1) == ascii("[") {
                let open = index - 1
                if codeRanges.contains(where: { $0.location <= open && open < NSMaxRange($0) }) {
                    return nil
                }
                let queryStart = index + 1
                return LinkContext(
                    range: NSRange(location: open, length: position - open),
                    query: ns.substring(with: NSRange(location: queryStart, length: position - queryStart))
                )
            }
            index -= 1
        }
        return nil
    }

    /// Replaces the context range with `[[target]]` (or `[[target|alias]]`).
    /// A `]]` already right after the context is reused instead of duplicated.
    static func applyLink(
        _ text: String,
        context: LinkContext,
        target: String,
        alias: String?
    ) -> Replacement {
        let ns = text as NSString
        let range = clamped(context.range, in: ns)
        let cursor = NSMaxRange(range)
        let cleanTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTarget.isEmpty else {
            return Replacement(text: text, selection: NSRange(location: cursor, length: 0))
        }

        var inner = cleanTarget
        if let alias {
            let cleanAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanAlias.isEmpty {
                inner += "|" + cleanAlias
            }
        }

        let existingClose = cursor + 2 <= ns.length
            && ns.substring(with: NSRange(location: cursor, length: 2)) == "]]"
        let link = "[[" + inner + (existingClose ? "" : "]]")
        let caret = range.location
            + (link as NSString).length
            + (existingClose ? 2 : 0)
        return Replacement(
            text: ns.replacingCharacters(in: range, with: link),
            selection: NSRange(location: caret, length: 0)
        )
    }

    // MARK: Attachments

    /// `![[path]]`, or `![[path|alt]]` when an alt text is given.
    static func imageMarkdown(path: String, alt: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let cleanAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanAlt.isEmpty {
            return "![[" + normalized + "]]"
        }
        return "![[" + normalized + "|" + cleanAlt + "]]"
    }

    /// `[[path|name]]`, or `[[path]]` when no display name is given.
    static func fileLinkMarkdown(path: String, name: String) -> String {
        let normalized = path.replacingOccurrences(of: "\\", with: "/")
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleanName.isEmpty {
            return "[[" + normalized + "]]"
        }
        return "[[" + normalized + "|" + cleanName + "]]"
    }

    // MARK: - Line machinery

    private struct PrefixChange {
        let remove: Int
        let insert: String
    }

    private struct LineSlice {
        let start: Int
        let contentEnd: Int
        let end: Int
    }

    private struct LineEdit {
        let slice: LineSlice
        let oldPrefixLength: Int
        let newPrefixLength: Int
        let newFull: String
    }

    /// Applies a prefix change to every line the selection touches and maps the
    /// selection through the length deltas so the same text stays selected.
    private static func rewritingLines(
        _ text: String,
        selection: NSRange,
        transform: (NSString, Int) -> PrefixChange
    ) -> Replacement {
        let ns = text as NSString
        let sel = clamped(selection, in: ns)
        let slices = lineSlices(in: ns)
        let affected = affectedLines(selection: sel, slices: slices)

        var edits: [LineEdit] = []
        edits.reserveCapacity(slices.count)
        for (index, slice) in slices.enumerated() {
            let contentRange = NSRange(location: slice.start, length: slice.contentEnd - slice.start)
            let terminatorRange = NSRange(location: slice.contentEnd, length: slice.end - slice.contentEnd)
            let content = ns.substring(with: contentRange) as NSString
            let terminator = ns.substring(with: terminatorRange)

            var remove = 0
            var insert = ""
            if affected.contains(index) {
                let change = transform(content, index - affected.lowerBound)
                remove = min(max(change.remove, 0), content.length)
                insert = change.insert
            }
            let body = content.substring(from: remove)
            edits.append(LineEdit(
                slice: slice,
                oldPrefixLength: remove,
                newPrefixLength: (insert as NSString).length,
                newFull: insert + body + terminator
            ))
        }

        var newText = ""
        var newLength = 0
        var newStarts: [Int] = []
        newStarts.reserveCapacity(edits.count)
        for edit in edits {
            newStarts.append(newLength)
            newText += edit.newFull
            newLength += (edit.newFull as NSString).length
        }

        func mapped(_ offset: Int) -> Int {
            let index = lineIndex(containing: offset, slices: slices)
            let edit = edits[index]
            let local = offset - edit.slice.start
            let mappedLocal: Int
            if local < edit.oldPrefixLength {
                // Inside a prefix that is being replaced or removed: stay in
                // the prefix area of the new line.
                mappedLocal = min(local, edit.newPrefixLength)
            } else {
                mappedLocal = edit.newPrefixLength + (local - edit.oldPrefixLength)
            }
            return newStarts[index] + mappedLocal
        }

        let start = mapped(sel.location)
        let end = mapped(NSMaxRange(sel))
        return Replacement(
            text: newText,
            selection: NSRange(location: start, length: max(0, end - start))
        )
    }

    /// Splits into lines at UTF-16 offsets. A document ending in a line break
    /// gets one extra empty line, which is where the caret can sit after it.
    private static func lineSlices(in ns: NSString) -> [LineSlice] {
        if ns.length == 0 {
            return [LineSlice(start: 0, contentEnd: 0, end: 0)]
        }
        var slices: [LineSlice] = []
        var cursor = 0
        while cursor < ns.length {
            var start = 0
            var end = 0
            var contentsEnd = 0
            ns.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: cursor, length: 0))
            slices.append(LineSlice(start: start, contentEnd: contentsEnd, end: end))
            if end <= cursor { break }
            cursor = end
        }
        if let last = slices.last,
           last.end == ns.length,
           last.contentEnd < last.end,
           isLineBreak(ns.character(at: ns.length - 1)) {
            slices.append(LineSlice(start: ns.length, contentEnd: ns.length, end: ns.length))
        }
        return slices
    }

    /// Last line whose start is at or before `offset`; line starts and the
    /// trailing empty line therefore belong to the line that begins there.
    private static func lineIndex(containing offset: Int, slices: [LineSlice]) -> Int {
        var result = 0
        for (index, slice) in slices.enumerated() {
            if slice.start <= offset {
                result = index
            } else {
                break
            }
        }
        return result
    }

    /// Lines touched by the selection. A selection that ends exactly at a line
    /// start leaves that next line alone.
    private static func affectedLines(selection: NSRange, slices: [LineSlice]) -> ClosedRange<Int> {
        let start = lineIndex(containing: selection.location, slices: slices)
        guard selection.length > 0 else { return start...start }
        let last = lineIndex(containing: NSMaxRange(selection) - 1, slices: slices)
        return start...max(start, last)
    }

    // MARK: Prefix detection

    private static func headingPrefixLength(_ content: NSString) -> Int? {
        var count = 0
        while count < content.length, count < 6, content.character(at: count) == ascii("#") {
            count += 1
        }
        guard count > 0, count < content.length, content.character(at: count) == ascii(" ") else {
            return nil
        }
        return count + 1
    }

    private static func bulletPrefixLength(_ content: NSString) -> Int? {
        guard content.length >= 2 else { return nil }
        let marker = content.character(at: 0)
        guard marker == ascii("-") || marker == ascii("*") || marker == ascii("+") else { return nil }
        guard content.character(at: 1) == ascii(" ") else { return nil }
        return 2
    }

    private static func orderedPrefix(_ content: NSString) -> (length: Int, number: Int)? {
        var index = 0
        while index < content.length, isDigit(content.character(at: index)) {
            index += 1
        }
        guard index > 0, index + 1 < content.length else { return nil }
        guard content.character(at: index) == ascii("."),
              content.character(at: index + 1) == ascii(" ")
        else { return nil }
        let digits = content.substring(with: NSRange(location: 0, length: index))
        guard let number = Int(digits) else { return nil }
        return (index + 2, number)
    }

    private static func quotePrefixLength(_ content: NSString) -> Int? {
        guard content.length >= 2 else { return nil }
        guard content.character(at: 0) == ascii(">"), content.character(at: 1) == ascii(" ") else {
            return nil
        }
        return 2
    }

    // MARK: Code fences and inline code

    /// Ranges of fenced code, opening line start through closing line end.
    private static func fencedRanges(in ns: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var fence: String?
        var fenceStart = 0
        for slice in lineSlices(in: ns) {
            let content = ns.substring(
                with: NSRange(location: slice.start, length: slice.contentEnd - slice.start)
            )
            let trimmed = content.trimmingCharacters(in: .whitespaces)
            if let marker = fence {
                if trimmed.hasPrefix(marker) {
                    ranges.append(NSRange(location: fenceStart, length: slice.end - fenceStart))
                    fence = nil
                }
            } else if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                fence = String(trimmed.prefix(3))
                fenceStart = slice.start
            }
        }
        if fence != nil {
            ranges.append(NSRange(location: fenceStart, length: ns.length - fenceStart))
        }
        return ranges
    }

    private static func isInsideFence(_ position: Int, in ns: NSString) -> Bool {
        fencedRanges(in: ns).contains { range in
            range.location <= position && position < NSMaxRange(range)
        }
    }

    /// Code spans delimited by backtick runs of matching length. An unmatched
    /// run is literal text and scanning continues after it, mirroring
    /// `WikiLinkParser`.
    private static func inlineCodeRanges(in line: NSString) -> [NSRange] {
        var ranges: [NSRange] = []
        var index = 0
        while index < line.length {
            guard line.character(at: index) == ascii("`") else {
                index += 1
                continue
            }
            var run = 1
            while index + run < line.length, line.character(at: index + run) == ascii("`") {
                run += 1
            }
            var cursor = index + run
            var closed = false
            while cursor < line.length {
                guard line.character(at: cursor) == ascii("`") else {
                    cursor += 1
                    continue
                }
                var closingRun = 1
                while cursor + closingRun < line.length,
                      line.character(at: cursor + closingRun) == ascii("`") {
                    closingRun += 1
                }
                if closingRun == run {
                    ranges.append(NSRange(location: index, length: cursor + closingRun - index))
                    index = cursor + closingRun
                    closed = true
                    break
                }
                cursor += closingRun
            }
            if !closed {
                // An unmatched run is ordinary text; keep scanning after it.
                index += run
            }
        }
        return ranges
    }

    // MARK: Small helpers

    private static func clamped(_ range: NSRange, in ns: NSString) -> NSRange {
        let location = min(max(range.location, 0), ns.length)
        let remaining = ns.length - location
        let length = min(max(range.length, 0), remaining)
        return NSRange(location: location, length: length)
    }

    private static func unchanged(_ text: String, selection: NSRange) -> Replacement {
        Replacement(text: text, selection: clamped(selection, in: text as NSString))
    }

    private static func isLineBreak(_ value: unichar) -> Bool {
        value == ascii("\n") || value == ascii("\r")
    }

    private static func isDigit(_ value: unichar) -> Bool {
        value >= ascii("0") && value <= ascii("9")
    }

    private static func ascii(_ character: Character) -> unichar {
        unichar(character.asciiValue ?? 0)
    }
}
