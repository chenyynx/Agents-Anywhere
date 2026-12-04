import SwiftUI
import UIKit

/// The pending-send stack (notice redesign batch 3): waiting messages sit
/// right-aligned above the composer, under the toast/Diff slot and over the
/// approval dock. Bottom-up the page reads composer → approval dock → this
/// stack → toast/Diff slot.
///
/// It draws the newest waiting message as a user bubble
/// (`CodePageTheme.userBubbleFill`) and, under it, a status capsule:
/// 「您已离线。重新连接后将发送您的消息。」 for one offline message, or
/// 「N 条等待中 · …」 for several, which opens the waiting sheet. A failed
/// drain keeps its retry on the capsule (the old `SendQueueBanner`'s job).
///
/// It sits unconditionally in the chat page's bottom stack and is empty
/// (zero height, no inset, no gap) when nothing waits; the inset and the gap
/// above the approval dock apply only while it shows something, decided in
/// this leaf so the page body never observes the queue. With the
/// `PendingSendStack` kill switch off it is always empty.
///
/// Haptics: the sheet cue and a refused recall are claimed through
/// `HapticGate.claimPopupHaptic()`, so a refused recall — which also raises
/// the composer notice's warning — buzzes once, not twice. Copy follows the
/// turn action bar: the bottom toast 「已复制消息」 plays its light impact,
/// and the plain `.selection` fires only when no slot took the toast, so a
/// copy is never silent.
struct PendingSendStackView: View {
    let model: SessionChatModel
    /// Opens one of a waiting message's attachments, exactly like the settled
    /// bubble's tap (the same page-owned preview).
    var onAttachment: (V2AttachmentContent, UIImage?) -> Void = { _, _ in }
    /// Matches the transcript's user rows so a message does not jump sideways
    /// when it moves from the stack into the timeline.
    var horizontalInset: CGFloat = 0
    /// The gap above the approval dock while something waits.
    var bottomGap: CGFloat = 0

    @State private var showsWaitingSheet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let items = model.pendingStackItems
        let capsule = PendingSendCapsule.resolve(
            count: items.count,
            pause: model.session.queuePauseForDisplay,
            isOffline: model.session.isSendPathOffline,
            agentName: model.agentName)
        VStack(alignment: .trailing, spacing: 8) {
            if let newest = items.last {
                PendingSendBubble(item: newest, model: model,
                                  onAttachment: onAttachment,
                                  deckEdges: min(items.count - 1, 2))
                    .id(newest.id)
                    .transition(.opacity)
            }
            if let capsule {
                PendingSendStatusCapsule(
                    capsule: capsule,
                    onOpen: { showsWaitingSheet = true },
                    onRetry: { Task { await model.retrySendQueue() } })
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, items.isEmpty ? 0 : horizontalInset)
        .padding(.bottom, items.isEmpty ? 0 : bottomGap)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: items.map(\.id))
        .sheet(isPresented: $showsWaitingSheet) {
            PendingSendWaitingSheet(model: model, onAttachment: onAttachment)
        }
        // Every popup vibrates: the sheet's arrival, a capsule turning into a
        // failure the user must act on, and a refused recall.
        .sensoryFeedback(.impact(weight: .light), trigger: showsWaitingSheet) { _, shown in
            shown && HapticGate.claimPopupHaptic()
        }
        .sensoryFeedback(.warning, trigger: capsule?.tone) { old, new in
            new == .failure && old != .failure && HapticGate.claimPopupHaptic()
        }
        // The refusal also lands in the composer notice, which claims the
        // same gate: whichever cue claims first plays, the other is dropped.
        .sensoryFeedback(.warning, trigger: model.recallRefusalTick) { _, _ in
            HapticGate.claimPopupHaptic()
        }
        // The reconnect upload/resume trigger lives in the model
        // (`SessionChatModel.resumeSendQueueAfterReconnect`), so it does not
        // depend on this view being on screen.
        .onChange(of: items.isEmpty) { _, empty in
            if empty { showsWaitingSheet = false }
        }
        .accessibilityIdentifier("chat.pending.stack")
    }
}

/// One waiting message, drawn with the settled user bubble's tokens so it
/// does not change colour, corner or padding when it moves into the timeline.
/// The long press opens 显示完整消息 / 撤回发送 / 复制.
struct PendingSendBubble: View {
    let item: V2QueuedMessage
    let model: SessionChatModel
    /// The scoped toast slot that shows this bubble's copy toast. Nil: the
    /// chat page's shared slot (the stack's bubble). The waiting sheet passes
    /// its own host, because a page-level slot would draw behind the sheet.
    var toastHost: String? = nil
    /// Lines shown before truncating; the menu's 显示完整消息 shows the rest.
    var lineLimit: Int? = 4
    /// Opens an attachment with the page's own preview, like the settled row.
    var onAttachment: (V2AttachmentContent, UIImage?) -> Void = { _, _ in }
    /// Called after a successful recall (the waiting sheet closes on it so the
    /// restored draft is in view).
    var onRecalled: () -> Void = {}
    /// How many older waiting cards peek above this one (the official
    /// `CardDeck`): each is inset 10 pt per side and offset 4 pt up. The
    /// sheet's list rows pass 0.
    var deckEdges: Int = 0

    @Environment(\.colorScheme) private var colorScheme
    @State private var showsFullMessage = false
    @State private var copyTick = 0
    @State private var recallTick = 0

    private var resolvedAttachments: [ChatMessageAttachment] {
        model.session.attachmentPreviews.resolve(item.attachments.map(\.content),
                                                 clientID: item.id)
    }

    var body: some View {
        let attachments = resolvedAttachments
        HStack(alignment: .bottom, spacing: 0) {
            Spacer(minLength: CodePageTheme.userBubbleLeadingGutter)
            VStack(alignment: .trailing, spacing: 8) {
                if item.content.isEmpty, !attachments.isEmpty {
                    // An attachment-only card is the bubble itself.
                    CodeAttachmentRow(files: attachments,
                                      state: { _ in .complete },
                                      onAttachment: openAttachment,
                                      loadThumbnail: model.thumbnail)
                }
                if !item.content.isEmpty {
                    Text(verbatim: item.content)
                        .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                        .fontWeight(CodePageTheme.toolRowFontWeight)
                        .foregroundStyle(CodePageTheme.userBubbleText.resolved(for: colorScheme))
                        .lineLimit(lineLimit)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .padding(.horizontal, CodePageTheme.userBubbleHorizontalPadding)
                        .padding(.vertical, CodePageTheme.userBubbleVerticalPadding)
                        .background {
                            RoundedRectangle(cornerRadius: CodePageTheme.userBubbleCornerRadius,
                                             style: .continuous)
                                .fill(CodePageTheme.userBubbleFill.resolved(for: colorScheme))
                        }
                        // Official queue card: the attachment sits behind the
                        // text bubble and only a sliver peeks above it
                        // (pp 2026-12-05) — not a full card stacked on top.
                        .background(alignment: .top) {
                            attachmentPeek(attachments)
                        }
                }
            }
            .background(alignment: .top) {
                // Official `CardDeck`: the older waiting cards sit behind the
                // newest one, inset 10 pt per side and 4 pt up, so only their
                // top edge shows (measured on the 2-message capture).
                if deckEdges > 0 {
                    ZStack(alignment: .top) {
                        ForEach(1...deckEdges, id: \.self) { depth in
                            RoundedRectangle(cornerRadius: CodePageTheme.userBubbleCornerRadius,
                                             style: .continuous)
                                .fill(CodePageTheme.userBubbleFill.resolved(for: colorScheme))
                                .padding(.horizontal, CGFloat(depth) * 10)
                                .offset(y: -CGFloat(depth) * 4)
                        }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .contentShape(.contextMenuPreview,
                          RoundedRectangle(cornerRadius: CodePageTheme.userBubbleCornerRadius,
                                           style: .continuous))
            .contextMenu { menu }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .sheet(isPresented: $showsFullMessage) {
            PendingSendFullMessageSheet(text: item.content)
        }
        .sensoryFeedback(.impact(weight: .light), trigger: showsFullMessage) { _, shown in
            shown && HapticGate.claimPopupHaptic()
        }
        // Fallback only: the toast slot plays the copy's light impact. The
        // `.selection` fires when no slot took the toast, so a copy is never
        // silent.
        .sensoryFeedback(.selection, trigger: copyTick)
        .sensoryFeedback(.impact(weight: .light), trigger: recallTick) { _, _ in HapticGate.claimPopupHaptic() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(String(localized: "长按可显示完整消息、撤回发送或复制"))
        .accessibilityAction(named: Text(String(localized: "撤回发送"))) { recall() }
        .accessibilityIdentifier("chat.pending.bubble")
    }

    @ViewBuilder private var menu: some View {
        if !item.content.isEmpty {
            Button {
                showsFullMessage = true
            } label: {
                Label { Text(String(localized: "显示完整消息")) } icon: {
                    PendingMenuIcon(name: "anthropicon.arrowsOut")
                }
            }
        }
        Button {
            recall()
        } label: {
            Label { Text(String(localized: "撤回发送")) } icon: {
                PendingMenuIcon(name: "anthropicon.x")
            }
        }
        if !item.content.isEmpty {
            Button {
                UIPasteboard.general.string = item.content
                if !BottomToastCenter.shared.post(.copied, host: toastHost) {
                    copyTick += 1
                }
            } label: {
                Label { Text(String(localized: "复制")) } icon: {
                    PendingMenuIcon(name: "anthropicon.copy")
                }
            }
        }
    }

    private func recall() {
        guard model.recallQueuedMessage(id: item.id) else { return }
        recallTick += 1
        onRecalled()
    }

    /// A queued attachment whose bytes are not on the server yet has no file
    /// to download; only an image can be routed from its local bytes (the
    /// page's local-image preview). A document card stays inert instead of
    /// firing a download that can only 404 behind an unrelated error.
    private func openAttachment(_ content: V2AttachmentContent, thumbnail: UIImage?) {
        if content.isImage || item.isUploadComplete {
            onAttachment(content, thumbnail)
        }
    }

    /// A 9 pt sliver of the queued image, drawn above the text bubble and
    /// behind its rounded card. The rest of the image stays hidden, matching
    /// the official queue card (pp 2026-12-05).
    @ViewBuilder
    private func attachmentPeek(_ attachments: [ChatMessageAttachment]) -> some View {
        if !attachments.isEmpty {
            Group {
                if let image = peekImage(attachments) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: CodePageTheme.userBubbleCornerRadius,
                                     style: .continuous)
                        .fill(CodePageTheme.userBubbleFill.resolved(for: colorScheme))
                }
            }
            .frame(height: 9)
            .frame(maxWidth: .infinity)
            .clipped()
            .clipShape(UnevenRoundedRectangle(
                topLeadingRadius: CodePageTheme.userBubbleCornerRadius,
                bottomLeadingRadius: 0,
                bottomTrailingRadius: 0,
                topTrailingRadius: CodePageTheme.userBubbleCornerRadius,
                style: .continuous))
            .offset(y: -9)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private func peekImage(_ attachments: [ChatMessageAttachment]) -> UIImage? {
        for attachment in attachments where attachment.content.isImage {
            if let data = attachment.previewData, let image = UIImage(data: data) {
                return image
            }
        }
        return nil
    }

    private var accessibilityLabel: String {
        var parts = [String(localized: "等待发送的消息")]
        if !item.content.isEmpty { parts.append(item.content) }
        if !item.attachments.isEmpty {
            parts.append(String(localized: "\(item.attachments.count) 个附件"))
        }
        return parts.joined(separator: "，")
    }
}

/// The official Chat line (`QueuedMessagesLine`): a full-width, flat
/// `userBubbleFill` capsule with centred 13 pt text, not the small floating
/// `PillChrome` the Code page uses (pp 2026-12-05). The retry keeps a 44 pt
/// hit area that reaches outside the capsule, so offering it never grows the
/// capsule.
struct PendingSendStatusCapsule: View {
    let capsule: PendingSendCapsule
    let onOpen: () -> Void
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var retrySize: CGFloat = 13

    /// How far the retry's hit area reaches above and below its ~21 pt line
    /// so it is ~44 pt tall (past the 33 pt capsule, inside the 44 pt row).
    private static let retryHitOutset: CGFloat = 12

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                Text(verbatim: capsule.text)
                    // Official Chat page line: 13 pt inside the compact
                    // 24 pt capsule, not the 15/33 Code-page pill.
                    .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .footnote))
                    .fontWeight(CodePageTheme.toolRowFontWeight)
                    .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // The official line is full-width with the text starting
                    // at its leading padding, not centred and not trailing.
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            // Fill the capsule so the line spans the column.
            .frame(maxWidth: .infinity, alignment: .leading)
            // One message has nothing more to show: the capsule is a label.
            .allowsHitTesting(capsule.opensSheet)
            .accessibilityHint(capsule.opensSheet
                ? String(localized: "轻点查看等待中的消息") : "")
            .accessibilityIdentifier("chat.pending.capsule")
            if capsule.offersRetry {
                Button(action: onRetry) {
                    Text(String(localized: "重试"))
                        .font(Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: retrySize,
                                                            weight: CodePageTheme.markdownHeadingWeight)))
                        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                        .frame(minWidth: 44)
                        // 44 pt hit area without growing the capsule: pad,
                        // take the shape, then give the layout back.
                        .padding(.vertical, Self.retryHitOutset)
                        .contentShape(Rectangle())
                        .padding(.vertical, -Self.retryHitOutset)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.pending.retry")
            }
        }
        // The official Chat line is a 24 pt capsule in a 44 pt row; the fill
        // is the waiting bubble's own token.
        .pillChrome(minHeight: 24, fill: CodePageTheme.userBubbleFill.resolved(for: colorScheme))
        .frame(minHeight: 44)
    }
}

/// 「N 条消息等待中」: every waiting message, oldest first, each with the
/// same long-press menu as the stack's bubble.
struct PendingSendWaitingSheet: View {
    let model: SessionChatModel
    /// The same page-owned attachment preview the stack's bubble uses.
    var onAttachment: (V2AttachmentContent, UIImage?) -> Void = { _, _ in }

    /// The sheet's own toast slot: a copy's toast must be drawn over the
    /// sheet, not by the chat page slot it covers.
    private static let toastHost = "pending-send-waiting"

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var titleSize: CGFloat = 15

    var body: some View {
        let items = model.pendingStackItems
        NavigationStack {
            ScrollView {
                VStack(alignment: .trailing, spacing: 8) {
                    ForEach(items) { item in
                        // The official sheet puts `QueuedMessageStatusLabel`
                        // under every bubble, not once at the top.
                        VStack(spacing: 8) {
                            PendingSendBubble(item: item, model: model,
                                              toastHost: Self.toastHost,
                                              onAttachment: onAttachment,
                                              onRecalled: { dismiss() })
                                .frame(maxWidth: .infinity, alignment: .trailing)
                            if let status = rowStatusText {
                                PendingSendRowStatus(text: status)
                            }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, CodePageTheme.userBubbleHorizontalPadding)
                .padding(.vertical, CodePageTheme.userBubbleVerticalPadding)
            }
            .overlay(alignment: .bottom) {
                BottomToastSlot(host: Self.toastHost)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // The shared `SheetCloseToolbar` draws the Anthropicon X
                // (`anthropicon.x`) for every sheet, this one included.
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 2) {
                        Text(String(localized: "\(items.count) 条消息等待中"))
                            .font(Font(MarkdownFontFactory.font(name: CodePageTheme.sansFontName, size: titleSize,
                                                                weight: CodePageTheme.markdownHeadingWeight)))
                            .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                        Text(String(localized: "\(model.agentName) 会尽快读取这些消息"))
                            .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .footnote))
                            .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        // The official sheet is the same warm page surface as the chat, not
        // the system glass the old AA sheets use (pp 2026-12-05).
        .presentationBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor))
        .toolbarBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
        .onChange(of: items.isEmpty) { _, empty in
            if empty { dismiss() }
        }
    }

    /// The official row label (`QueuedMessageStatusLabel`): one status under
    /// every waiting bubble. `resolve(count: 1)` gives the bare reason.
    private var rowStatusText: String? {
        PendingSendCapsule.resolve(
            count: 1,
            pause: model.session.queuePauseForDisplay,
            isOffline: model.session.isSendPathOffline,
            agentName: model.agentName
        )?.text
    }
}

/// One menu glyph in the same 19 pt slot as the copy button's artwork.
/// `MenuArtwork` uses each asset's intrinsic extent, so the 13 pt X and the
/// 20x8 double arrow read smaller than the 19 pt copy icon (pp 2026-12-05).
private struct PendingMenuIcon: View {
    let name: String
    var side: CGFloat = 19

    var body: some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(width: side, height: side)
    }
}

/// One centred status line under a waiting bubble in the sheet.
private struct PendingSendRowStatus: View {
    let text: String
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(verbatim: text)
            .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .footnote))
            .fontWeight(CodePageTheme.toolRowFontWeight)
            .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }
}

/// 显示完整消息: the whole waiting message, selectable.
struct PendingSendFullMessageSheet: View {
    let text: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(verbatim: text)
                    .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                    .fontWeight(CodePageTheme.toolRowFontWeight)
                    .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, CodePageTheme.userBubbleHorizontalPadding)
                    .padding(.vertical, CodePageTheme.userBubbleVerticalPadding)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { SheetCloseToolbar { dismiss() } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor))
        .toolbarBackground(Color(uiColor: CodePageTheme.pageBackgroundUIColor), for: .navigationBar)
        .toolbarBackground(.visible, for: .navigationBar)
    }
}
