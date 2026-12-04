import Foundation

/// Lets `*`/`**` emphasis open and close next to Chinese, Japanese and Korean
/// text the way readers expect.
///
/// CommonMark decides whether a `*` run can open or close emphasis from its
/// neighbours (the "flanking" rules), and those rules assume words are
/// separated by spaces. In `是**“把它做对”的加固层**，` the opening `**` sits
/// between a letter (`是`) and punctuation (`“`), so it is not left-flanking
/// and the whole span stays literal. Models write this constantly.
///
/// The fix is a word joiner (U+2060, general category Cf: neither whitespace
/// nor punctuation, so the parser treats it like a letter) on the punctuation
/// side of such a run, which makes the run flanking. Only runs with a CJK
/// letter or CJK punctuation on one side are touched, so Latin text parses
/// exactly as before. The joiners are removed from the parsed result again.
enum CJKEmphasisSource {
  static let marker: Unicode.Scalar = "\u{2060}"

  /// The source with joiners added, or nil when nothing needed one.
  static func prepare(_ input: String) -> String? {
    guard input.utf8.contains(42) else { return nil }  // "*"
    // Every CJK letter and CJK punctuation mark this cares about is >= U+2E80.
    guard input.unicodeScalars.contains(where: { $0.value >= 0x2E80 }) else { return nil }

    let scalars = Array(input.unicodeScalars)
    var output = String.UnicodeScalarView()
    output.reserveCapacity(scalars.count + 8)
    var inserted = false
    var fence: (character: Unicode.Scalar, length: Int)?
    var atLineStart = true
    var i = 0

    while i < scalars.count {
      let scalar = scalars[i]

      if atLineStart {
        atLineStart = false
        // Fenced code blocks are copied verbatim.
        let line = lineBounds(scalars, from: i)
        if let opener = fenceMarker(scalars, line) {
          if let open = fence {
            if opener.character == open.character, opener.length >= open.length,
              opener.closes
            {
              fence = nil
            }
          } else {
            fence = (opener.character, opener.length)
          }
          output.append(contentsOf: scalars[line])
          i = line.upperBound
          continue
        }
        if fence != nil {
          output.append(contentsOf: scalars[line])
          i = line.upperBound
          continue
        }
      }

      switch scalar {
      case "\n":
        output.append(scalar)
        atLineStart = true
        i += 1
      case "\\":
        // A backslash escape: copy it and the escaped character as they are.
        output.append(scalar)
        if i + 1 < scalars.count, scalars[i + 1] != "\n" {
          output.append(scalars[i + 1])
          i += 2
        } else {
          i += 1
        }
      case "`":
        // A code span on this line is copied verbatim; an unmatched run of
        // backticks is literal text.
        var run = i
        while run < scalars.count, scalars[run] == "`" { run += 1 }
        let length = run - i
        if let close = closingBackticks(scalars, from: run, length: length) {
          output.append(contentsOf: scalars[i..<close])
          i = close
        } else {
          output.append(contentsOf: scalars[i..<run])
          i = run
        }
      case "*":
        var end = i
        while end < scalars.count, scalars[end] == "*" { end += 1 }
        let previous = i > 0 ? scalars[i - 1] : nil
        let next = end < scalars.count ? scalars[end] : nil
        switch (kind(previous), kind(next)) {
        case (.other, .punctuation)
        where isCJKLetter(previous!) || isCJKPunctuation(next!):
          output.append(contentsOf: scalars[i..<end])
          output.append(marker)
          inserted = true
        case (.punctuation, .other)
        where isCJKLetter(next!) || isCJKPunctuation(previous!):
          output.append(marker)
          output.append(contentsOf: scalars[i..<end])
          inserted = true
        default:
          output.append(contentsOf: scalars[i..<end])
        }
        i = end
      default:
        output.append(scalar)
        i += 1
      }
    }
    return inserted ? String(output) : nil
  }

  /// The parsed document without the joiners `prepare` added.
  static func strip(_ document: AttributedString) -> AttributedString {
    // Scalar-exact: a string search may treat the default-ignorable joiner
    // specially. A joiner the reply itself carried goes too (rare, invisible).
    var result = document
    while let index = result.unicodeScalars.firstIndex(of: marker) {
      result.unicodeScalars.remove(at: index)
    }
    return result
  }

  // MARK: - Classification

  private enum Kind { case whitespace, punctuation, other }

  /// CommonMark's three classes; the start or end of the text counts as whitespace.
  private static func kind(_ scalar: Unicode.Scalar?) -> Kind {
    guard let scalar else { return .whitespace }
    if scalar.properties.isWhitespace { return .whitespace }
    switch scalar.properties.generalCategory {
    case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
      .initialPunctuation, .finalPunctuation, .otherPunctuation,
      .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
      return .punctuation
    default:
      return .other
    }
  }

  private static func isCJKLetter(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x2E80...0x2FDF,  // radicals
      0x3040...0x30FF,  // kana
      0x3100...0x312F, 0x3130...0x318F,  // bopomofo, hangul compatibility jamo
      0x31A0...0x31FF,
      0x3400...0x4DBF, 0x4E00...0x9FFF,  // CJK ideographs
      0xAC00...0xD7AF,  // hangul syllables
      0xF900...0xFAFF,
      0xFF10...0xFF19, 0xFF21...0xFF3A, 0xFF41...0xFF5A,  // fullwidth digits/letters
      0xFF66...0xFF9F,  // halfwidth katakana
      0x20000...0x3134F:
      return true
    default:
      return false
    }
  }

  private static func isCJKPunctuation(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.value {
    case 0x3000...0x303F,  // CJK symbols and punctuation (、。「」『』【】…)
      0xFE10...0xFE1F, 0xFE30...0xFE4F,  // vertical and compatibility forms
      0xFF01...0xFF0F, 0xFF1A...0xFF20, 0xFF3B...0xFF40, 0xFF5B...0xFF65:  // fullwidth ！，：（）
      return true
    default:
      return false
    }
  }

  // MARK: - Code

  private static func lineBounds(_ scalars: [Unicode.Scalar], from start: Int) -> Range<Int> {
    var end = start
    while end < scalars.count, scalars[end] != "\n" { end += 1 }
    return start..<end
  }

  /// A fence line: up to three spaces, then three or more backticks or tildes.
  /// `closes` is false when anything but spaces follows (only an opener may
  /// carry an info string).
  private static func fenceMarker(
    _ scalars: [Unicode.Scalar], _ line: Range<Int>
  ) -> (character: Unicode.Scalar, length: Int, closes: Bool)? {
    var i = line.lowerBound
    var indent = 0
    while i < line.upperBound, scalars[i] == " ", indent < 4 {
      indent += 1
      i += 1
    }
    guard indent < 4, i < line.upperBound else { return nil }
    let character = scalars[i]
    guard character == "`" || character == "~" else { return nil }
    var end = i
    while end < line.upperBound, scalars[end] == character { end += 1 }
    let length = end - i
    guard length >= 3 else { return nil }
    let rest = scalars[end..<line.upperBound]
    if character == "`", rest.contains("`") { return nil }
    let closes = rest.allSatisfy { $0 == " " || $0 == "\t" }
    return (character, length, closes)
  }

  /// The index just past a backtick run of exactly `length` on the same line.
  private static func closingBackticks(
    _ scalars: [Unicode.Scalar], from start: Int, length: Int
  ) -> Int? {
    var i = start
    while i < scalars.count, scalars[i] != "\n" {
      guard scalars[i] == "`" else {
        i += 1
        continue
      }
      var run = i
      while run < scalars.count, scalars[run] == "`" { run += 1 }
      if run - i == length { return run }
      i = run
    }
    return nil
  }
}
