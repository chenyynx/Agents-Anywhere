import Foundation

/// One line of a note's YAML frontmatter, in file order.
nonisolated struct WikiProperty: Identifiable, Equatable, Sendable {
    let key: String
    let value: String
    /// Keeps duplicate top-level keys distinct in `ForEach`; YAML allows them
    /// and hand-written notes do repeat keys.
    let order: Int

    var id: String { "\(key)#\(order)" }
}

/// A read-only view of a note's leading YAML block.
///
/// 250 of the 363 notes in the SecondBrain vault start with frontmatter. The
/// reading page shows those keys as properties instead of letting CommonMark
/// render `---` and `title: …` as body text. This is deliberately not a YAML
/// parser: only top-level `key: value` lines are understood, which is exactly
/// what the read-only property block needs. Editing still shows the raw file.
nonisolated struct WikiFrontmatter: Equatable, Sendable {
    let properties: [WikiProperty]
    let body: String

    static func parse(_ markdown: String) -> WikiFrontmatter {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")

        guard let opening = lines.first,
              opening.trimmingCharacters(in: .whitespaces) == "---"
        else {
            return WikiFrontmatter(properties: [], body: markdown)
        }

        guard let closing = lines.dropFirst().firstIndex(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed == "---" || trimmed == "..."
        }) else {
            // An unterminated block is almost certainly body text (or a broken
            // file). Show it as written rather than swallowing the note.
            return WikiFrontmatter(properties: [], body: markdown)
        }

        var properties: [WikiProperty] = []
        for line in lines[1..<closing] {
            // Nested YAML and list continuations are indented; skip them so a
            // child key does not masquerade as a top-level property.
            guard !line.hasPrefix(" "), !line.hasPrefix("\t") else { continue }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#"),
                  let colon = trimmed.firstIndex(of: ":")
            else { continue }

            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            let raw = String(trimmed[trimmed.index(after: colon)...])
                .trimmingCharacters(in: .whitespaces)
            let value = display(raw)
            // A key whose value is only a nested block (`nested:` followed by
            // indented lines) carries nothing useful in a read-only row.
            guard !value.isEmpty else { continue }
            properties.append(WikiProperty(key: key, value: value, order: properties.count))
        }

        var bodyLines = Array(lines[(closing + 1)...])
        while bodyLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            bodyLines.removeFirst()
        }
        return WikiFrontmatter(
            properties: properties,
            body: bodyLines.joined(separator: "\n")
        )
    }

    /// Arrays (`[a, b]`) read as `a · b`; quotes around a single value are
    /// dropped. Everything else is shown as written.
    private static func display(_ raw: String) -> String {
        var value = raw
        if value.hasPrefix("["), value.hasSuffix("]") {
            value = String(value.dropFirst().dropLast())
            return splitArray(value).joined(separator: " · ")
        }
        return unquote(value)
    }

    /// Splits `[a, "b, c", d]` on commas outside quotes.
    private static func splitArray(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var quote: Character?

        for character in value {
            if let active = quote {
                current.append(character)
                if character == active { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
                current.append(character)
            } else if character == "," {
                parts.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        parts.append(current)

        return parts
            .map { unquote($0.trimmingCharacters(in: .whitespaces)) }
            .filter { !$0.isEmpty }
    }

    private static func unquote(_ value: String) -> String {
        guard value.count >= 2 else { return value }
        if (value.hasPrefix("\"") && value.hasSuffix("\"")) ||
            (value.hasPrefix("'") && value.hasSuffix("'")) {
            return String(value.dropFirst().dropLast())
        }
        return value
    }
}
