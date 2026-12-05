# Notice redesign batch 3 — pending-send stack: integration note

**Integrated** on `feat/notice-redesign-1` (2026-12-05). This page stays as the
batch-3 design record, not as pending work.

## What landed

- `SessionChatView` mounts `PendingSendStackView(model:)` in the bottom stack:
  composer → approval dock → pending stack → toast/Diff slot. The page no
  longer draws `statusOverlay`, `takeoverPill` or `CommandSuccessToast`.
- `SendQueueBanner` stands down while the switch is ON (it still renders only
  when the switch is OFF). The status capsule carries the pause reason and the
  failure retry (`model.retrySendQueue()`).
- `QueuedMessageRow` in the timeline tail is no longer drawn while the switch
  is ON; waiting messages draw in the stack, and from `.sending` on the message
  is the normal optimistic pending bubble in the timeline.
- Composer: `ChatComposerDock` keeps the offline send key live via
  `effectiveCanSend = canSend || sessionChat?.acceptsOfflineSend`, so
  `SessionChatModel.send` routes the send into the queue. Stop-on-sync is
  untouched: `isStreaming`, `canStop`, the affordance's stop/queue shapes and
  `ComposerSendDecision` are unchanged.
- Transcript inset: the stack is part of the measured bottom controls, so the
  transcript's bottom inset follows it exactly as it follows the dock.

## Kill switch

`PendingSendStack.enabled` (Models/Chat/PendingSendStack.swift), default ON.
OFF: `defaults write <bundle> PendingSendStack.enabled -bool NO` (tests use
`PendingSendStack.override`). OFF restores: send key disabled offline, draft
stays in the composer, queue rows in the timeline tail, `SendQueueBanner` in
the bottom controls above the approval dock (it no longer floats at the top —
the top overlay is gone).

## Copy

All batch-3 strings are in `Localizable.xcstrings` (commit `d869bf3ed`):
「您已离线。重新连接后将发送您的消息。」「%lld 条等待中」「消息发送失败」
「Claude 会尽快读取这些消息」「%lld 条消息等待中」「显示完整消息」「撤回发送」
「这条消息已在发送，无法撤回。」「等待发送的消息」「轻点查看等待中的消息」
「长按可显示完整消息、撤回发送或复制」

## Queue follow-ups landed with the integration

- A waiting bubble's 复制 posts the bottom toast 「已复制消息」 and falls back
  to the plain `.selection` only when no toast slot takes it, so a copy is
  never silent (`PendingSendStackView.swift`).
- `completeQueuedUploads` is single flight (opening / reconnect / retry can
  overlap) and `resumeSendQueueAfterReconnect` queues one more pass instead of
  dropping a reconnect that arrives mid-recovery
  (`SessionChatModel.swift`; tests in `SendQueueTests.swift`).
