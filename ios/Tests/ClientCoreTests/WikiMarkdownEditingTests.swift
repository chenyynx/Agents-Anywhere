import Foundation
import Testing
@testable import ClientCore

/// Pins the pure editing core: every case goes through UTF-16 `NSRange`s, so
/// Chinese and emoji selections are the regression risk this suite guards.
@Suite struct WikiMarkdownEditingTests {
    // MARK: wrap

    @Test func wrapsChineseSelectionAndKeepsItSelected() {
        let replacement = WikiMarkdownEditing.wrap(
            "你好世界",
            selection: NSRange(location: 2, length: 2),
            marker: "**"
        )
        #expect(replacement.text == "你好**世界**")
        #expect(replacement.selection == NSRange(location: 4, length: 2))
    }

    @Test func secondTapOnBoldUnwrapsTheInnerSelection() {
        // The first tap leaves the selection on the inner text; the second must
        // remove the pair around it, not add another one.
        let replacement = WikiMarkdownEditing.wrap(
            "你好**世界**",
            selection: NSRange(location: 4, length: 2),
            marker: "**"
        )
        #expect(replacement.text == "你好世界")
        #expect(replacement.selection == NSRange(location: 2, length: 2))
    }

    @Test func selectionDrawnAroundTheMarkersUnwrapsThem() {
        let replacement = WikiMarkdownEditing.wrap(
            "你好**世界**尾",
            selection: NSRange(location: 2, length: 6),
            marker: "**"
        )
        #expect(replacement.text == "你好世界尾")
        #expect(replacement.selection == NSRange(location: 2, length: 2))
    }

    @Test func wrapUsesUTF16OffsetsAroundEmoji() {
        // 😀 occupies two UTF-16 units; the selection covers 赞 only.
        let replacement = WikiMarkdownEditing.wrap(
            "😀赞👍",
            selection: NSRange(location: 2, length: 1),
            marker: "`"
        )
        #expect(replacement.text == "😀`赞`👍")
        #expect(replacement.selection == NSRange(location: 3, length: 1))
    }

    @Test func aCaretGetsAnEmptyPairWithTheCaretInTheMiddle() {
        let replacement = WikiMarkdownEditing.wrap(
            "前😀后",
            selection: NSRange(location: 3, length: 0),
            marker: "**"
        )
        #expect(replacement.text == "前😀****后")
        #expect(replacement.selection == NSRange(location: 5, length: 0))
    }

    @Test func aCaretInsideAnEmptyPairRemovesIt() {
        let replacement = WikiMarkdownEditing.wrap(
            "前****后",
            selection: NSRange(location: 3, length: 0),
            marker: "**"
        )
        #expect(replacement.text == "前后")
        #expect(replacement.selection == NSRange(location: 1, length: 0))
    }

    @Test func outOfBoundsSelectionsAreClampedToTheDocument() {
        let replacement = WikiMarkdownEditing.wrap(
            "abc",
            selection: NSRange(location: 10, length: 5),
            marker: "*"
        )
        #expect(replacement.text == "abc**")
        #expect(replacement.selection == NSRange(location: 4, length: 0))
    }

    // MARK: headings

    @Test func headingAddsReplacesAndRemovesThePrefix() {
        let added = WikiMarkdownEditing.toggleHeading(
            "标题",
            selection: NSRange(location: 0, length: 0),
            level: 1
        )
        #expect(added.text == "# 标题")
        #expect(added.selection == NSRange(location: 2, length: 0))

        let replaced = WikiMarkdownEditing.toggleHeading(
            "# 标题",
            selection: NSRange(location: 2, length: 0),
            level: 2
        )
        #expect(replaced.text == "## 标题")

        let removed = WikiMarkdownEditing.toggleHeading(
            "## 标题",
            selection: NSRange(location: 3, length: 0),
            level: 2
        )
        #expect(removed.text == "标题")
        #expect(removed.selection == NSRange(location: 0, length: 0))
    }

    @Test func headingAppliesToEverySelectedLine() {
        let text = "第一行😀\n第二行\n### 第三"
        let replacement = WikiMarkdownEditing.toggleHeading(
            text,
            selection: NSRange(location: 0, length: (text as NSString).length),
            level: 2
        )
        #expect(replacement.text == "## 第一行😀\n## 第二行\n## 第三")
    }

    @Test func selectionEndingAtALineStartLeavesThatLineAlone() {
        let replacement = WikiMarkdownEditing.toggleHeading(
            "甲\n乙",
            selection: NSRange(location: 0, length: 2), // "甲\n"
            level: 1
        )
        #expect(replacement.text == "# 甲\n乙")
    }

    // MARK: bullet lists

    @Test func bulletTogglesOnAndOffAcrossLines() {
        let text = "甲\n乙"
        let selection = NSRange(location: 0, length: (text as NSString).length)

        let added = WikiMarkdownEditing.toggleBulletList(text, selection: selection)
        #expect(added.text == "- 甲\n- 乙")
        #expect(added.selection == NSRange(location: 2, length: 5))

        let removed = WikiMarkdownEditing.toggleBulletList(added.text, selection: added.selection)
        #expect(removed.text == "甲\n乙")
    }

    @Test func bulletTogglesEachLineIndependently() {
        let text = "- 甲\n乙"
        let replacement = WikiMarkdownEditing.toggleBulletList(
            text,
            selection: NSRange(location: 0, length: (text as NSString).length)
        )
        #expect(replacement.text == "甲\n- 乙")
    }

    @Test func onlyLinesTouchedByTheSelectionChange() {
        let text = "甲\n乙\n丙"
        let replacement = WikiMarkdownEditing.toggleBulletList(
            text,
            selection: NSRange(location: 2, length: 1) // 乙
        )
        #expect(replacement.text == "甲\n- 乙\n丙")
    }

    @Test func bulletConvertsNumberedLines() {
        let replacement = WikiMarkdownEditing.toggleBulletList(
            "1. 甲",
            selection: NSRange(location: 0, length: 0)
        )
        #expect(replacement.text == "- 甲")
    }

    @Test func bulletSelectionAroundEmojiStaysOnTheSameText() {
        let replacement = WikiMarkdownEditing.toggleBulletList(
            "😀\n乙",
            selection: NSRange(location: 0, length: 3) // "😀\n"
        )
        #expect(replacement.text == "- 😀\n乙")
        #expect(replacement.selection == NSRange(location: 2, length: 3))
    }

    // MARK: numbered lists

    @Test func numberedListNumbersTheSelectionFromOne() {
        let text = "甲\n乙\n丙"
        let replacement = WikiMarkdownEditing.toggleNumberedList(
            text,
            selection: NSRange(location: 0, length: (text as NSString).length)
        )
        #expect(replacement.text == "1. 甲\n2. 乙\n3. 丙")
    }

    @Test func numberedListRenumbersAndFillsMissingMarkers() {
        let replacement = WikiMarkdownEditing.toggleNumberedList(
            "5. 甲\n乙",
            selection: NSRange(location: 0, length: 6)
        )
        #expect(replacement.text == "1. 甲\n2. 乙")
    }

    @Test func aFullyNumberedSelectionTogglesOff() {
        let replacement = WikiMarkdownEditing.toggleNumberedList(
            "1. 甲\n2. 乙",
            selection: NSRange(location: 0, length: 9)
        )
        #expect(replacement.text == "甲\n乙")
    }

    @Test func numberedListKeepsTheCaretAfterTheInsertedMarker() {
        let replacement = WikiMarkdownEditing.toggleNumberedList(
            "甲",
            selection: NSRange(location: 0, length: 0)
        )
        #expect(replacement.text == "1. 甲")
        #expect(replacement.selection == NSRange(location: 3, length: 0))
    }

    // MARK: quotes

    @Test func quoteTogglesOnAndOffAcrossLines() {
        let text = "甲\n乙"
        let selection = NSRange(location: 0, length: (text as NSString).length)

        let quoted = WikiMarkdownEditing.toggleQuote(text, selection: selection)
        #expect(quoted.text == "> 甲\n> 乙")
        #expect(quoted.selection == NSRange(location: 2, length: 5))

        let unquoted = WikiMarkdownEditing.toggleQuote(quoted.text, selection: quoted.selection)
        #expect(unquoted.text == "甲\n乙")
    }

    // MARK: code blocks

    @Test func codeBlockWrapsASelectionWithFencesOnTheirOwnLines() {
        let text = "前\nlet x = 1\n后"
        let replacement = WikiMarkdownEditing.insertCodeBlock(
            text,
            selection: NSRange(location: 2, length: 9) // "let x = 1"
        )
        #expect(replacement.text == "前\n```\nlet x = 1\n```\n后")
        #expect(replacement.selection == NSRange(location: 6, length: 9))
    }

    @Test func codeBlockSplitsTheLineWhenTheSelectionSitsMidLine() {
        let replacement = WikiMarkdownEditing.insertCodeBlock(
            "看 ab 吧",
            selection: NSRange(location: 2, length: 2) // "ab"
        )
        #expect(replacement.text == "看 \n```\nab\n```\n 吧")
    }

    @Test func codeBlockWithACaretInsertsAnEmptyBlockAndCentersTheCaret() {
        let replacement = WikiMarkdownEditing.insertCodeBlock(
            "前",
            selection: NSRange(location: 1, length: 0)
        )
        #expect(replacement.text == "前\n```\n\n```")
        #expect(replacement.selection == NSRange(location: 6, length: 0))
    }

    @Test func codeBlockDoesNotDoubleTheBreakWhenTheSelectionEndsWithOne() {
        let text = "a\nb\nc"
        let replacement = WikiMarkdownEditing.insertCodeBlock(
            text,
            selection: NSRange(location: 0, length: 4) // "a\nb\n"
        )
        #expect(replacement.text == "```\na\nb\n```\nc")
    }

    // MARK: Return key

    @Test func returnContinuesBulletMarkers() {
        let text = "- 项目"
        let replacement = WikiMarkdownEditing.newlineReplacement(
            text,
            selection: NSRange(location: (text as NSString).length, length: 0)
        )
        #expect(replacement?.text == "- 项目\n- ")
        #expect(replacement?.selection == NSRange(location: 7, length: 0))
    }

    @Test func returnKeepsTheBulletMarkerCharacter() {
        #expect(
            WikiMarkdownEditing.newlineReplacement("* a", selection: NSRange(location: 3, length: 0))?.text
                == "* a\n* "
        )
        #expect(
            WikiMarkdownEditing.newlineReplacement("+ a", selection: NSRange(location: 3, length: 0))?.text
                == "+ a\n+ "
        )
    }

    @Test func returnIncrementsOrderedNumbers() {
        let replacement = WikiMarkdownEditing.newlineReplacement(
            "9. 事项",
            selection: NSRange(location: 5, length: 0)
        )
        #expect(replacement?.text == "9. 事项\n10. ")
        #expect(replacement?.selection == NSRange(location: 10, length: 0))
    }

    @Test func returnContinuesQuotes() {
        #expect(
            WikiMarkdownEditing.newlineReplacement("> 引用", selection: NSRange(location: 4, length: 0))?.text
                == "> 引用\n> "
        )
    }

    @Test func returnOnAnEmptyItemDropsTheMarkerWithoutAnExtraBlankLine() {
        let replacement = WikiMarkdownEditing.newlineReplacement(
            "甲\n- \n乙",
            selection: NSRange(location: 4, length: 0) // end of "- "
        )
        #expect(replacement?.text == "甲\n\n乙")
        #expect(replacement?.selection == NSRange(location: 2, length: 0))
    }

    @Test func returnOnAnEmptyNumberedItemExitsTheList() {
        let replacement = WikiMarkdownEditing.newlineReplacement(
            "1. ",
            selection: NSRange(location: 3, length: 0)
        )
        #expect(replacement?.text == "")
        #expect(replacement?.selection == NSRange(location: 0, length: 0))
    }

    @Test func returnOnAnEmptyQuoteKeepsOneBlankLine() {
        let replacement = WikiMarkdownEditing.newlineReplacement(
            "> \n下一行",
            selection: NSRange(location: 2, length: 0)
        )
        #expect(replacement?.text == "\n下一行")
    }

    @Test func returnFallsBackToPlainNewlinesOutsideListLines() {
        #expect(WikiMarkdownEditing.newlineReplacement(
            "普通文字",
            selection: NSRange(location: 4, length: 0)
        ) == nil)
        #expect(WikiMarkdownEditing.newlineReplacement(
            "# 标题",
            selection: NSRange(location: 4, length: 0)
        ) == nil)
    }

    @Test func returnDoesNothingMidLineOrWithASelection() {
        #expect(WikiMarkdownEditing.newlineReplacement(
            "- 项目",
            selection: NSRange(location: 1, length: 0) // mid-line caret
        ) == nil)
        #expect(WikiMarkdownEditing.newlineReplacement(
            "- 项目",
            selection: NSRange(location: 0, length: 2) // selection, not a caret
        ) == nil)
    }

    // MARK: [[ link context

    @Test func linkContextFindsAnOpenBracketBeforeTheCaret() throws {
        let text = "见 [[笔记"
        let context = try #require(WikiMarkdownEditing.linkContext(
            in: text,
            cursor: (text as NSString).length
        ))
        #expect(context.query == "笔记")
        #expect(context.range == NSRange(location: 2, length: 4))
    }

    @Test func linkContextWorksRightAfterTheOpeningBrackets() throws {
        let context = try #require(WikiMarkdownEditing.linkContext(in: "[[", cursor: 2))
        #expect(context.query == "")
        #expect(context.range == NSRange(location: 0, length: 2))
    }

    @Test func linkContextQueryKeepsEmojiIntact() throws {
        let text = "[[😀a"
        let context = try #require(WikiMarkdownEditing.linkContext(
            in: text,
            cursor: (text as NSString).length
        ))
        #expect(context.query == "😀a")
        #expect(context.range == NSRange(location: 0, length: 5))
    }

    @Test func aCaretBeforeTheClosingBracketsStillCompletes() throws {
        let context = try #require(WikiMarkdownEditing.linkContext(in: "[[甲]]", cursor: 3))
        #expect(context.query == "甲")
    }

    @Test func linkContextStopsAtClosingBrackets() {
        #expect(WikiMarkdownEditing.linkContext(in: "[[甲]]尾", cursor: 6) == nil)
    }

    @Test func linkContextStopsAtAliasAndHeadingSeparators() {
        #expect(WikiMarkdownEditing.linkContext(in: "[[甲|别", cursor: 5) == nil)
        #expect(WikiMarkdownEditing.linkContext(in: "[[甲#标", cursor: 5) == nil)
    }

    @Test func linkContextDoesNotCrossALineBreak() {
        #expect(WikiMarkdownEditing.linkContext(in: "[[甲\n乙", cursor: 5) == nil)
        #expect(WikiMarkdownEditing.linkContext(in: "[[甲\n", cursor: 4) == nil)
    }

    @Test func aSingleBracketIsNotALinkContext() {
        #expect(WikiMarkdownEditing.linkContext(in: "a[bc", cursor: 4) == nil)
        #expect(WikiMarkdownEditing.linkContext(in: "前[[", cursor: 0) == nil)
    }

    @Test func linkContextIgnoresFencedCode() {
        let text = "```\n[[甲\n```"
        #expect(WikiMarkdownEditing.linkContext(in: text, cursor: 7) == nil)
    }

    @Test func linkCompletionWorksAfterAFenceCloses() throws {
        let text = "```\nx\n```\n[[甲"
        let context = try #require(WikiMarkdownEditing.linkContext(
            in: text,
            cursor: (text as NSString).length
        ))
        #expect(context.query == "甲")
    }

    @Test func linkContextIgnoresInlineCode() {
        #expect(WikiMarkdownEditing.linkContext(in: "`[[甲`", cursor: 4) == nil)
    }

    @Test func linkCompletionWorksAfterInlineCodeCloses() throws {
        let text = "`x` [[甲"
        let context = try #require(WikiMarkdownEditing.linkContext(
            in: text,
            cursor: (text as NSString).length
        ))
        #expect(context.query == "甲")
    }

    // MARK: applyLink

    @Test func applyLinkReplacesTheContextAndClosesTheLink() throws {
        let text = "见 [[笔"
        let context = try #require(WikiMarkdownEditing.linkContext(
            in: text,
            cursor: (text as NSString).length
        ))
        let replacement = WikiMarkdownEditing.applyLink(
            text,
            context: context,
            target: "笔记/甲",
            alias: nil
        )
        #expect(replacement.text == "见 [[笔记/甲]]")
        #expect(replacement.selection == NSRange(location: (replacement.text as NSString).length, length: 0))
    }

    @Test func applyLinkDoesNotDuplicateClosingBrackets() {
        let text = "见 [[笔]]中"
        let context = WikiMarkdownEditing.LinkContext(range: NSRange(location: 2, length: 3), query: "笔")
        let replacement = WikiMarkdownEditing.applyLink(text, context: context, target: "笔记", alias: nil)
        #expect(replacement.text == "见 [[笔记]]中")
        #expect(replacement.selection == NSRange(location: 8, length: 0))
    }

    @Test func applyLinkWritesATrimmedAlias() {
        let context = WikiMarkdownEditing.LinkContext(range: NSRange(location: 0, length: 3), query: "甲")
        let replacement = WikiMarkdownEditing.applyLink("[[甲", context: context, target: "甲", alias: " 别名 ")
        #expect(replacement.text == "[[甲|别名]]")
    }

    @Test func applyLinkLeavesTheTextAloneWhenTheTargetIsBlank() {
        let text = "见 [[  "
        let context = WikiMarkdownEditing.LinkContext(range: NSRange(location: 2, length: 3), query: "  ")
        let replacement = WikiMarkdownEditing.applyLink(text, context: context, target: "   ", alias: "别名")
        #expect(replacement.text == text)
        #expect(replacement.selection == NSRange(location: 5, length: 0))
    }

    // MARK: attachment markdown

    @Test func imageMarkdownNormalizesPathSeparators() {
        #expect(
            WikiMarkdownEditing.imageMarkdown(path: "附件\\图 1.png", alt: "图")
                == "![[附件/图 1.png|图]]"
        )
        #expect(
            WikiMarkdownEditing.imageMarkdown(path: "附件\\图.png", alt: " ")
                == "![[附件/图.png]]"
        )
    }

    @Test func fileLinkMarkdownWritesADisplayNameWhenGiven() {
        #expect(
            WikiMarkdownEditing.fileLinkMarkdown(path: "附件\\报告.pdf", name: "报告")
                == "[[附件/报告.pdf|报告]]"
        )
        #expect(
            WikiMarkdownEditing.fileLinkMarkdown(path: "附件/报告.pdf", name: "")
                == "[[附件/报告.pdf]]"
        )
    }
}
