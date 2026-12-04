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
/// Mounting is the integration pass's: this view lays out nothing around
/// itself (no horizontal inset, no bottom gap) and is empty when nothing
/// waits, so it can sit unconditionally in the bottom stack. With the
/// `PendingSendStack` kill switch off it is always empty.
struct PendingSendStackView: View {
    let model: SessionChatModel

    @State private var showsWaitingSheet = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let items = model.pendingStackItems
        let capsule = PendingSendCapsule.resolve(
            count: items.count,
            pause: model.session.queuePauseForDisplay,
            isOffline: model.session.isSendPathOffline)
        VStack(alignment: .trailing, spacing: 8) {
            if let newest = items.last {
                PendingSendBubble(item: newest, model: model)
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
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: items.map(\.id))
        .sheet(isPresented: $showsWaitingSheet) {
            PendingSendWaitingSheet(model: model)
        }
        // Every popup vibrates: the sheet's arrival, a capsule turning into a
        // failure the user must act on, and a refused recall.
        .sensoryFeedback(.impact(weight: .light), trigger: showsWaitingSheet) { _, shown in shown }
        .sensoryFeedback(.warning, trigger: capsule?.tone) { old, new in
            new == .failure && old != .failure
        }
        .sensoryFeedback(.warning, trigger: model.recallRefusalTick)
        // Uploads are never attempted offline (they could only fail and pin a
        // sticky pause); finish them once the path is back so the head can
        // pass the drain's upload gate.
        // A sticky offline pause left by a failed upload is lifted the same
        // way the old banner's retry did; a failure pause still waits for the
        // user. Kill switch off: nothing here, exactly the old behaviour.
        .task(id: model.session.isSendPathOffline) {
            guard PendingSendStack.enabled, !model.session.isSendPathOffline else { return }
            if model.session.sendQueue.explicitPause == .offline {
                await model.retrySendQueue()
            } else if model.session.sendQueue.items.contains(where: { !$0.isUploadComplete }) {
                await model.completeQueuedUploads()
            }
        }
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
    /// Lines shown before truncating; the menu's 显示完整消息 shows the rest.
    var lineLimit: Int? = 4
    /// Called after a successful recall (the waiting sheet closes on it so the
    /// restored draft is in view).
    var onRecalled: () -> Void = {}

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
                if !attachments.isEmpty {
                    CodeAttachmentRow(files: attachments,
                                      state: { _ in .complete },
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
        .sensoryFeedback(.impact(weight: .light), trigger: showsFullMessage) { _, shown in shown }
        .sensoryFeedback(.selection, trigger: copyTick)
        .sensoryFeedback(.impact(weight: .light), trigger: recallTick)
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
                Label(String(localized: "显示完整消息"), menuSymbol: "anthropicon.expand")
            }
        }
        Button {
            recall()
        } label: {
            Label(String(localized: "撤回发送"), menuSymbol: "anthropicon.edit")
        }
        if !item.content.isEmpty {
            Button {
                UIPasteboard.general.string = item.content
                copyTick += 1
            } label: {
                Label(String(localized: "复制"), menuSymbol: "anthropicon.copy")
            }
        }
    }

    private func recall() {
        guard model.recallQueuedMessage(id: item.id) else { return }
        recallTick += 1
        onRecalled()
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

/// The status line under the pending bubble, in the official pill chrome
/// (fill + 1 px hairline + soft shadow, 33 pt visual height inside a 44 pt
/// target). The chrome values are `TurnSummaryBand`'s (the official
/// `PillChrome`); batch 1 extracts a shared `PillChrome`, and the integration
/// pass should swap this private copy for it.
struct PendingSendStatusCapsule: View {
    let capsule: PendingSendCapsule
    let onOpen: () -> Void
    let onRetry: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onOpen) {
                Text(verbatim: capsule.text)
                    .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                    .fontWeight(CodePageTheme.toolRowFontWeight)
                    .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .buttonStyle(.plain)
            // One message has nothing more to show: the capsule is a label.
            .allowsHitTesting(capsule.opensSheet)
            .accessibilityHint(capsule.opensSheet
                ? String(localized: "轻点查看等待中的消息") : "")
            .accessibilityIdentifier("chat.pending.capsule")
            if capsule.offersRetry {
                Button(action: onRetry) {
                    Text(String(localized: "重试"))
                        .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                        .fontWeight(.semibold)
                        .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                }
                .buttonStyle(.plain)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .accessibilityIdentifier("chat.pending.retry")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 33)
        .background(Capsule().fill(Color(uiColor: .systemBackground)))
        .overlay(
            Capsule().strokeBorder(hairline, lineWidth: 1 / max(displayScale, 1))
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.30 : 0.06),
                radius: 4, y: 1)
        .frame(minHeight: 44)
    }

    /// `TurnSummaryBand.borderColor`: #BBBBBB on light (official 3x capture),
    /// white 12% on dark.
    private var hairline: Color {
        colorScheme == .dark ? Color.white.opacity(0.12) : Color(white: 187.0 / 255.0)
    }
}

/// 「N 条消息等待中」: every waiting message, oldest first, each with the
/// same long-press menu as the stack's bubble.
struct PendingSendWaitingSheet: View {
    let model: SessionChatModel

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let items = model.pendingStackItems
        NavigationStack {
            ScrollView {
                VStack(alignment: .trailing, spacing: 8) {
                    ForEach(items) { item in
                        PendingSendBubble(item: item, model: model,
                                          onRecalled: { dismiss() })
                    }
                }
                .padding(.horizontal, CodePageTheme.userBubbleHorizontalPadding)
                .padding(.vertical, CodePageTheme.userBubbleVerticalPadding)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                SheetCloseToolbar { dismiss() }
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 2) {
                        Text(String(localized: "\(items.count) 条消息等待中"))
                            .font(.custom(CodePageTheme.sansFontName, size: 15, relativeTo: .body))
                            .fontWeight(.semibold)
                            .foregroundStyle(AppTheme.composerControlGlyph(colorScheme))
                        Text(String(localized: "Claude 会尽快读取这些消息"))
                            .font(.custom(CodePageTheme.sansFontName, size: 13, relativeTo: .footnote))
                            .foregroundStyle(CodePageTheme.text400Color.resolved(for: colorScheme))
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .onChange(of: items.isEmpty) { _, empty in
            if empty { dismiss() }
        }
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
    }
}
