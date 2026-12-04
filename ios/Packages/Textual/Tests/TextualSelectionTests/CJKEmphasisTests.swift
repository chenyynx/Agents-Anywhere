import Foundation
import Testing
@testable import Textual

@Suite
struct CJKEmphasisTests {
  @Test(arguments: [
    ("M2 是**“把它做对”的加固层**，M1", "“把它做对”的加固层"),
    ("请看**「设置」**页面", "「设置」"),
    ("中文*斜体“引号”*结束", "斜体“引号”"),
  ])
  func emphasisOpensBesideCJKPunctuation(_ source: String, _ emphasized: String) throws {
    let result = try AttributedStringMarkdownParser.parse(source)
    let text = String(result.characters)
    #expect(!text.contains("*"))
    #expect(!text.contains("\u{2060}"))
    let styled = result.runs
      .filter { $0.inlinePresentationIntent?.isEmpty == false }
      .map { String(result[$0.range].characters) }
      .joined()
    #expect(styled == emphasized)
  }

  @Test func leavesLatinAndCodeAlone() {
    #expect(CJKEmphasisSource.prepare(#"a**"b"** latin"#) == nil)
    #expect(CJKEmphasisSource.prepare("这是**重要**的") == nil)
    #expect(CJKEmphasisSource.prepare("用 `是**“b` 测试") == nil)
    #expect(CJKEmphasisSource.prepare("```\n是**“b”**\n```") == nil)
    #expect(CJKEmphasisSource.prepare(#"是\**“b”"#) == nil)
  }

  @Test func insertsOnThePunctuationSide() {
    #expect(CJKEmphasisSource.prepare("是**“b”**，") == "是**\u{2060}“b”**，")
  }
}
