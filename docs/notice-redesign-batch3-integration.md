# Notice redesign batch 3 — pending-send stack: integration note

Branch `feat/notice-redesign-3` (from origin/core 71e6ac58e). Local commits only.
`SessionChatView.swift` was **not** edited; the integration pass owns these steps.

## 1. Mount the stack (bottom stack, SessionChatView `bottomControls`, ~line 600)

The bottom order, bottom-up, is composer → approval dock → pending stack → toast/Diff slot.
In the `VStack(spacing: 0)` that holds `SessionInteractionDock` and `ChatComposerDock`,
put the stack **above** `SessionInteractionDock` (and under whatever the toast/Diff slot becomes):

```swift
VStack(spacing: 0) {
    // toast / Diff slot (batch 2 + integration) goes here, above the stack
    PendingSendStackView(model: model)
        .padding(.horizontal, <the timeline's user-row horizontal inset>)
        .padding(.bottom, 8)          // gap above the approval dock, integration's call
        .traceChatLayout("pending-stack")
    SessionInteractionDock(...)      // approval dock (unchanged)
    if !showsQuestionCard { ChatComposerDock(...) }  // unchanged
}
```

- `PendingSendStackView` lays out nothing around itself (no inset, no gap) and is
  empty (zero height) when nothing waits or when the kill switch is off, so it can
  sit unconditionally. Give the padding conditionally (`!model.pendingStackItems.isEmpty`)
  if an empty 8 pt gap is unwanted.
- Horizontal inset: match the transcript's user bubbles so a message does not jump
  sideways when it moves from the stack into the timeline.
- Mind `SessionBandTranscriptInset` / `turnBandInset` (~558): the stack adds height to
  the bottom controls; the transcript's bottom inset must follow the bottom controls'
  measured height as it already does for the dock, otherwise the last row is covered.

## 2. What replaces SendQueueBanner

- `statusOverlay` (~1211): delete `SendQueueBanner(model: model).traceChatLayout("send-queue-banner")`.
  With the switch ON it already renders nothing (`SendQueueBanner` checks
  `!PendingSendStack.enabled`), so removing it is a no-op visually. If the integration
  wants the kill switch to keep restoring the banner, keep the line until the top
  overlay is deleted, or move it into the bottom stack guarded by `!PendingSendStack.enabled`.
- The banner's two jobs move to the status capsule: pause reason (offline / failure)
  and retry (`model.retrySendQueue()`, shown only for a failure pause).
- `QueuedMessageRow` in the timeline tail is no longer drawn while the switch is ON
  (`TimelineCollectionTailRow.visibleQueueItems` returns `[]`, and the tail's height is
  declared fixed). Waiting messages are drawn by the stack; from `.sending` on the
  message is the normal optimistic pending bubble in the timeline, unchanged.

## 3. Composer

- No SessionChatView change needed: `ChatComposerDock` computes
  `effectiveCanSend = canSend || sessionChat?.acceptsOfflineSend`, so the send key is
  live offline and `SessionChatModel.send` routes the send into the queue.
- Stop-on-sync is untouched: `isStreaming`, `canStop`, the affordance's stop/queue
  shapes and `ComposerSendDecision` are unchanged; only the idle send gate widened.

## 4. Kill switch

`PendingSendStack.enabled` (Models/Chat/PendingSendStack.swift), default ON.
OFF: `defaults write <bundle> PendingSendStack.enabled -bool NO` (tests use
`PendingSendStack.override`). OFF restores: send key disabled offline, draft stays in
the composer, queue rows in the timeline tail, `SendQueueBanner` at the top.

## 5. Copy to add to Localizable.xcstrings

「您已离线。重新连接后将发送您的消息。」「%lld 条等待中」「消息发送失败」
「Claude 会尽快读取这些消息」「%lld 条消息等待中」「显示完整消息」「撤回发送」
「这条消息已在发送，无法撤回。」「等待发送的消息」「轻点查看等待中的消息」
「长按可显示完整消息、撤回发送或复制」
