import SwiftUI
import UIKit

/// The `[[` link completion card shown while the caret sits inside an
/// unfinished wikilink.
///
/// The screen owns the data: it resolves the `LinkContext`, filters the note
/// list and performs creation. The panel only renders the current `query` and
/// the given matches, caps the visible rows at eight, and reports the pick,
/// create and close intents.
struct WikiLinkCompletionPanel: View {
    let query: String
    let notes: [WikiNoteSummary]
    let isCreating: Bool
    let errorText: String?
    var onPick: (WikiNoteSummary) -> Void
    var onCreate: () -> Void
    var onClose: () -> Void

    @Environment(\.colorScheme) private var scheme

    private static let maximumRows = 8
    private static let cornerRadius: CGFloat = 16

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var visibleNotes: [WikiNoteSummary] {
        Array(notes.prefix(Self.maximumRows))
    }

    /// Creating a note only makes sense once something has been typed, and
    /// only when the query does not already name a note exactly.
    private var showsCreateRow: Bool {
        guard !trimmedQuery.isEmpty else { return false }
        return isCreating || !hasExactMatch
    }

    private var hasExactMatch: Bool {
        let needle = trimmedQuery.lowercased()
        return notes.contains { note in
            note.title.lowercased() == needle
                || note.path.lowercased() == needle
                || Self.pathWithoutExtension(note.path).lowercased() == needle
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header

            if visibleNotes.isEmpty && !showsCreateRow {
                emptyRow
            } else {
                ForEach(visibleNotes) { note in
                    noteRow(note)
                    divider
                }
                if showsCreateRow {
                    createRow
                }
            }

            if let errorText, !errorText.isEmpty {
                divider
                Text(errorText)
                    .font(WikiStyle.font(12))
                    .foregroundStyle(WikiStyle.rose(scheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .fill(WikiStyle.card(scheme))
        )
        .overlay(
            RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
                .strokeBorder(
                    scheme == .dark ? Color.white.opacity(0.14) : WikiStyle.cardBorder(scheme),
                    lineWidth: 1 / UIScreen.main.scale
                )
        )
        .shadow(
            color: .black.opacity(scheme == .dark ? 0.42 : 0.10),
            radius: 18,
            x: 0,
            y: 8
        )
        .shadow(
            color: .black.opacity(scheme == .dark ? 0.20 : 0.03),
            radius: 1,
            x: 0,
            y: 1
        )
        .frame(maxWidth: .infinity)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(String(localized: "Link to note"))
                .font(WikiStyle.mono(10))
                .foregroundStyle(WikiStyle.secondary(scheme))
            Spacer(minLength: 8)
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(WikiStyle.secondary(scheme))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(localized: "Close")))
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 34)
    }

    private func noteRow(_ note: WikiNoteSummary) -> some View {
        Button {
            onPick(note)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(note.title)
                    .font(WikiStyle.font(15, weight: .medium))
                    .foregroundStyle(WikiStyle.ink(scheme))
                    .lineLimit(1)
                Text(note.path)
                    .font(WikiStyle.mono(10))
                    .foregroundStyle(WikiStyle.secondary(scheme).opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isCreating)
    }

    private var createRow: some View {
        Button(action: onCreate) {
            HStack(spacing: 8) {
                if isCreating {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                }
                Text(String(format: String(localized: "新建『%@』"), trimmedQuery))
                    .font(WikiStyle.font(14, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .foregroundStyle(WikiStyle.accent)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isCreating)
    }

    private var emptyRow: some View {
        Text(String(localized: "No matching notes"))
            .font(WikiStyle.font(13))
            .foregroundStyle(WikiStyle.secondary(scheme))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 14)
    }

    private var divider: some View {
        Rectangle()
            .fill(WikiStyle.hairline(scheme))
            .frame(height: 0.5)
            .padding(.leading, 14)
            .padding(.trailing, 14)
            .accessibilityHidden(true)
    }

    private static func pathWithoutExtension(_ path: String) -> String {
        path.hasSuffix(".md") ? String(path.dropLast(3)) : path
    }
}
