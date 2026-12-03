from __future__ import annotations

import hashlib
import json
import re
import time
from collections.abc import Callable, Iterable, Iterator, Mapping, Sequence
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass, replace
from typing import Any, Literal

from connector.changes import line_stat_payload
from connector.logging import logger
from connector.runtime_protocol import (
    AgentCallToolContent,
    CommandToolContent,
    ErrorSystemContent,
    FileChangeToolContent,
    GenericSystemContent,
    InputRequestToolContent,
    MarkdownMessageContent,
    McpToolContent,
    MessageTimelineItem,
    ReasoningSystemContent,
    RuntimeTimelineItem,
    SystemTimelineItem,
    TimelineSource,
    ToolCallContent,
    ToolResultContent,
    ToolTimelineContent,
    ToolTimelineItem,
    UnknownSystemContent,
    WebSearchToolContent,
    complete_tool_content,
    timeline_content_hash,
)
from connector.runtimes.claude.domain.context_report import (
    ClaudeContextProbe,
    is_context_report_text,
)
from connector.runtimes.claude.domain.models import claude_context_window
from connector.runtimes.claude.domain.session import ClaudeSession
from connector.runtimes.claude.timeline.block_order import (
    MessageBlockOrder,
    thinking_key,
)
from connector.runtimes.claude.timeline.diff_stats import (
    CLAUDE_FILE_CHANGE_TOOLS,
    claude_call_stat,
    claude_result_stat,
)
from connector.runtimes.claude.sdk.tasks import is_task_notification_text
from connector.runtimes.claude.sdk.title_tool import is_title_tool_name
from connector.runtimes.claude.sessions.subagent_oracle import (
    RawTranscriptScan,
    participation_ages_seconds,
    participation_times_ms,
    subagent_token_usage,
)
from connector.runtimes.claude.timeline.agent_calls import (
    AGENT_CARD_TERMINAL_STATUSES,
    ClaudeAgentCallCard,
    ClaudeAgentTaskOverlay,
    agent_task_terminal_status,
    claude_agent_call_content,
    closure_rank,
    complete_claude_agent_call_content,
    has_running_agent_tasks,
    is_async_agent_receipt,
    open_agent_task_ids,
    resolve_agent_card_status,
    resolve_resume_alias,
    resolve_resume_alias_from_scan,
    resolve_task_card_from_timeline,
    send_message_target,
)

CLAUDE_INTERRUPTED_REQUEST_MARKERS = frozenset(
    {
        "[Request interrupted by user]",
        "[Request interrupted by user for tool use]",
    }
)
CLAUDE_NO_RESPONSE_MARKER = "No response requested."

def is_interrupted_request_message(message: Any) -> bool:
    """Whether this transcript row is the CLI's own user-stop marker.

    The CLI persists ``[Request interrupted by user]`` (or the tool-use
    variant) immediately after a stop. It is the one durable trace of the
    cause: the wire rows cannot carry it — an aborted tool lands ``failed``,
    an interrupted thinking block ``done`` — and the turn-end notification
    only describes the current process. Both the live settle (which already
    knows the cause) and the history rebuild (which reads this marker) stamp
    the same turn-level key, so a rebuild cannot lose the notice.
    """

    if message_role(message) != "user":
        return False
    text = message_text(message)
    return text is not None and text.strip() in CLAUDE_INTERRUPTED_REQUEST_MARKERS


# Claude restarts the chain from a summary after /compact or an automatic
# compaction and persists that summary as a plain user message. `SessionMessage`
# carries no isCompactSummary flag, so these exact CLI sentences (captured by
# the 2026-10-02 probe) are the only marker we have. Both are matched: the
# longer the guard, the narrower the chance it eats a message the user wrote.
CLAUDE_COMPACT_SUMMARY_PREFIX = (
    "This session is being continued from a previous conversation that ran out of "
    "context. The summary below covers the earlier portion of the conversation."
)
# CLI chrome around a native slash command typed in the CLI's own input, which
# the wire replays as ordinary user messages (real session 84275e9e, 2026-10-02:
# 93b03c34 stdout echo, 767c8e9a command-name echo, prefixed by a caveat). None
# of it is conversation content: the CLI's own caveat says the command "was run
# directly in Claude Code, not sent to you as a request, and its output goes to
# the CLI, not to the model", the command name is the CLI dispatching its own
# input line, and the stdout/stderr echo is that CLI-bound output coming back.
# The tags live here, in the layer every other reader already depends on, so the
# compaction path (`markers.is_local_command_echo`) and the synthetic-control
# path cannot drift apart on what counts as chrome.
#
# Scope note: only zero-argument commands have been observed on the wire
# (`/compact`). Suppressing stdout/stderr echoes wholesale is therefore an
# evidence-backed guess about commands with arguments too; if such a command ever
# emits output a user must see, that case is reassessed here rather than the
# suppression being widened further.
CLAUDE_CAVEAT_PREFIX = "<local-command-caveat>"
CLAUDE_COMMAND_NAME_TAG = "<command-name>"
CLAUDE_LOCAL_COMMAND_ECHO_TAGS = (
    "<local-command-stdout>",
    "<local-command-stderr>",
)
CLAUDE_LOCAL_COMMAND_CHROME_PREFIXES = (
    CLAUDE_CAVEAT_PREFIX,
    CLAUDE_COMMAND_NAME_TAG,
    *CLAUDE_LOCAL_COMMAND_ECHO_TAGS,
)
# The wire's reasoning shapes. One set for the extraction, the revision rule
# and the display gate, so the three can never drift apart on what counts as
# reasoning.
REASONING_BLOCK_TYPES = frozenset({"thinking", "reasoning", "redacted_thinking"})


@dataclass(frozen=True, slots=True)
class ClaudeToolBlock:
    block_type: str
    tool_use_id: str
    tool_name: str | None = None
    tool_input: Any = None
    tool_result: Any = None
    is_error: bool = False
    is_synthetic: bool = False
    parent_tool_use_id: str | None = None
    tool_result_metadata: Mapping[str, Any] | None = None
    # Where this call sits inside its own message: the enclosing assistant
    # message id and the call's in-message index. Declared on the wire as
    # `source.nativeMessageId` / `source.blockIndex` so the server can order a
    # group of tool rows by truth instead of arrival time
    # (tool-order-inversion). The index is the running tool_use count for the
    # message — the engine streams one block per frame in model order, so the
    # count equals the model order — assigned by the projector, not the
    # frame's own `content` index (which is always 0). Carried on the block —
    # not just the item — so a later `tool_result` frame, which rebuilds the
    # row from the pending call, still restores both (the same reason `usage`
    # rides the block). Only a `tool_use` block carries them; a bare
    # `tool_result` frame has neither and degrades to None.
    block_index: int | None = None
    native_message_id: str | None = None
    # The call's absolute index in its message's content array (the scale the
    # reasoning/body rows use). ``block_index`` above stays the tool-only
    # ordinal; this one lets the server keep the message's real block order
    # when every sibling row declares it (pp 2026-11-19). Filled from the
    # full message content the history/turn-end projection holds; a bare live
    # frame cannot know it and leaves None.
    content_block_index: int | None = None
    #: Where ``content_block_index`` came from: ``"message"`` when it was read
    #: from the message's assembled ``content`` array (the CLI request
    #: ledger), None when derived or absent. Only ``"message"`` may drive the
    #: server's in-message repair (pp 2026-11-20).
    content_block_index_source: str | None = None
    # The per-call usage of the assistant frame this `tool_use` arrived on,
    # already enriched with the model/window keys (`enrich_usage`). Carried on
    # the block (not just the item) so the pending call keeps it: the later
    # `tool_result` write rebuilds the item from this block, and without the
    # carry that rewrite would strip the only usage a tool-only call left on
    # the timeline.
    usage: Mapping[str, Any] | None = None


@dataclass(frozen=True, slots=True)
class ClaudePendingToolCall:
    block: ClaudeToolBlock
    turn_id: str
    # History lookup only: the public SDK SessionMessage carries the original
    # tool_result body but drops transcript-level toolUseResult metadata.
    # Keeping the matched result lets a later incremental window rebuild the
    # same recoverable receipt shape before applying its task overlay.
    result_block: ClaudeToolBlock | None = None


@dataclass(frozen=True, slots=True)
class ClaudeSystemBlock:
    block_type: str
    block_index: int
    text: str | None = None
    metadata: Mapping[str, Any] | None = None


@dataclass(frozen=True, slots=True)
class _OpenAgentCardCandidate:
    """One open Agent card the sweep must judge, from either surface (D1).

    ``card`` is the process's own live record; ``published`` is the last item
    this session published for the id (which survives a connector restart in
    ``session.timeline_items`` while ``card`` does not). At least one of the
    two is always set — a candidate is never fabricated from nothing.
    """

    item_id: str
    card: ClaudeAgentCallCard | None
    published: RuntimeTimelineItem | None


class ClaudeMessageProjector:
    def __init__(
        self,
        tool_call_lookup: Mapping[str, ClaudePendingToolCall] | None = None,
        hidden_tool_use_ids: frozenset[str] | None = None,
        clock: Callable[[], float] | None = None,
        raw_scan_provider: (
            Callable[[ClaudeSession], RawTranscriptScan | None] | None
        ) = None,
        tool_result_metadata: Mapping[str, Mapping[str, Any]] | None = None,
    ) -> None:
        self._order_by_id: dict[str, int] = {}
        self._next_order_seq = 1
        self._tool_calls: dict[str, ClaudePendingToolCall] = {}
        self._tool_call_lookup = dict(tool_call_lookup or {})
        # In-message tool ordering (tool-order-inversion). The engine streams
        # one content block per frame, so a frame's `message.content` holds a
        # single `tool_use` and its index inside that frame is always 0 —
        # useless for ordering a message's tool rows against each other. The
        # engine does emit a message's tool_use blocks in model order, one frame
        # each, so arrival order is model order: `_tool_index_by_message` is the
        # running count of tool_use blocks seen for each message id, and
        # `_block_index_by_tool_use` remembers the index assigned to each
        # tool_use id so a re-projected frame (the same call published again,
        # e.g. the live frame then a history rebuild) reuses its index instead
        # of taking a fresh one — the assignment is idempotent per call.
        self._tool_index_by_message: dict[str, int] = {}
        self._block_index_by_tool_use: dict[str, int] = {}
        self._hidden_tool_use_ids: set[str] = set(hidden_tool_use_ids or ())
        # Wall-clock seam for the launch stamp on Agent cards (F5): the
        # never-started grace needs an age, and the wire frames carry none.
        # Injectable so tests can drive it; wall clock (not monotonic) because
        # it is compared against file mtimes, which are wall-clock.
        self._clock = clock if clock is not None else time.time
        # The per-session raw-transcript seam (alias-durability-tasks T1): the
        # persistence fallback of the resume-alias chain reads the engine's own
        # transcript through it. Injectable so tests drive the fallback with a
        # synthetic scan and never touch the real disk; the default is the
        # reader's memoized scanner (see `_read_session_raw_scan` below).
        self._raw_scan_provider = raw_scan_provider
        # The raw transcript's tool ``toolUseResult`` map, keyed by the
        # answering tool_use id (history rebuilds only). The SDK message
        # view drops it; without this a sync would republish a live Read row
        # without its truncation footnote (2026-11-02).
        self._tool_result_metadata = dict(tool_result_metadata or {})
        # Live answers the connector already knows (AskUserQuestion): the
        # interaction controller records the structured result when the user
        # answers, because the SDK's live tool_result frame carries no
        # ``toolUseResult``. Same shape as the transcript's map.
        self._live_tool_result_metadata: dict[str, Mapping[str, Any]] = {}
        # L2 subagent progress: live state of every Agent call card this
        # projector has minted, keyed by the card's stable item id. The card
        # carries the wire-projected content and the task-event overlay
        # separately so either writer can land first (see agent_calls.py).
        self._agent_cards: dict[str, ClaudeAgentCallCard] = {}
        # R4 resume-alias lineage (subagent-status-truth-tasks §3.3): a task
        # resumed through SendMessage keys its later frames on the SendMessage
        # tool_use id, so the live fold must route them back onto the original
        # dispatch card instead of minting a second one. The two maps are the
        # join: a task id learned from an Agent receipt (or an Agent call's own
        # agentId) -> the dispatch tool_use id(s) that produced it, and a
        # SendMessage tool_use id -> the task id it addresses. Both are read
        # only for lineage; SendMessage's own visibility is untouched.
        #
        # They are also the cache the persisted fallback warms (T1 A-2): a
        # resolution read off the raw transcript is backfilled here, so the
        # next frame of the same task takes the hot in-process path again.
        self._task_roots: dict[str, set[str]] = {}
        self._send_to_task: dict[str, str] = {}

    def note_tool_result_metadata(
        self,
        tool_use_id: str,
        metadata: Mapping[str, Any],
    ) -> None:
        """Record a live tool result the SDK frame does not carry.

        Today only AskUserQuestion uses this: the interaction controller knows
        the structured ``{questions, answers}`` when the user answers, and the
        completed row (and the answered card it feeds) must not depend on a
        later history rebuild to get it.
        """

        if tool_use_id and metadata:
            self._live_tool_result_metadata[tool_use_id] = dict(metadata)

    def message_item(
        self,
        session: ClaudeSession,
        turn_id: str,
        role: str,
        text: str,
        event: str,
        status: str = "done",
        client_message_id: str | None = None,
        native_item_id: str | None = None,
        native_item_type: str | None = None,
        item_id: str | None = None,
        revision: int = 1,
        attachments: tuple[Mapping[str, object], ...] = (),
        usage: Mapping[str, Any] | None = None,
        usage_model: str | None = None,
        content_block_index: int | None = None,
        content_block_index_source: str | None = None,
    ) -> RuntimeTimelineItem:
        stable_key = native_item_id or client_message_id or text
        resolved_item_id = item_id or (
            stable_message_item_id(session, native_item_id)
            if native_item_id
            else _stable_id(
                "message",
                session.session_id,
                session.external_session_id,
                turn_id,
                role,
                stable_key,
            )
        )
        order_seq = self.order_seq_for(resolved_item_id)
        metadata: dict[str, Any] = {}
        if attachments:
            metadata["attachments"] = [
                dict(attachment) for attachment in attachments
            ]
        if usage:
            # A message's per-call usage rides its content, the one channel
            # the server passes through, stores and replays verbatim. The
            # engine's own window declaration (the session probe) names the
            # model and the window the measurement belongs to.
            metadata["usage"] = enrich_usage(
                usage,
                model=usage_model,
                probe=session.context_probe,
            )
        return MessageTimelineItem(
            id=resolved_item_id,
            type="message",
            status=status,  # type: ignore[arg-type]
            role=role,  # type: ignore[arg-type]
            turn_id=turn_id,
            content=MarkdownMessageContent(text=text, metadata=metadata),
            source=TimelineSource(
                runtime="claude",
                external_session_id=session.external_session_id,
                turn_id=turn_id,
                native_item_id=native_item_id,
                native_item_type=native_item_type or role,
                event=event,
                client_message_id=client_message_id,
                content_block_index=content_block_index,
                content_block_index_source=content_block_index_source,
            ),
            revision=revision,
        ).to_platform_item(session_id=session.session_id, order_seq=order_seq)

    def order_seq_for(self, item_id: str) -> int:
        """Hand out one stable order slot per item id.

        This counter is the timeline's single allocator: compaction markers take
        their slot from it too, so a separator can never reuse a number a
        message already published and leave the two items in an arbitrary order.
        """

        order_seq = self._order_by_id.get(item_id)
        if order_seq is None:
            order_seq = self._next_order_seq
            self._next_order_seq += 1
            self._order_by_id[item_id] = order_seq
        return order_seq

    def move_reserved_order(self, reserved_item_id: str, item_id: str) -> None:
        """Move a live item's reserved order to its final SDK-backed ID."""

        if reserved_item_id == item_id:
            return
        order_seq = self._order_by_id.pop(reserved_item_id, None)
        if order_seq is not None:
            self._order_by_id.setdefault(item_id, order_seq)

    def tool_items_for_message(
        self,
        session: ClaudeSession,
        turn_id: str,
        message: Any,
        *,
        block_order: MessageBlockOrder | None = None,
    ) -> tuple[RuntimeTimelineItem, ...]:
        items: list[RuntimeTimelineItem] = []
        # A tool-only API call produces no message or reasoning row, so the
        # call's per-call usage (a pure tool_use frame's own) is stamped on
        # the tool rows it minted — otherwise nothing on the timeline would
        # carry the newest measurement until the next call streams text.
        # `message_usage` returns None for user frames (tool results) and for
        # subagent sidechain frames.
        usage = enrich_usage(
            message_usage(message),
            model=message_model(message),
            probe=session.context_probe,
        )
        # The absolute content index of each call in THIS message. The index
        # must come from the message's assembled content array — never from a
        # line's own position, which is block *completion* order and inverted
        # every text+tool message on the OpenAI-format channel
        # (pp 2026-11-20). ``block_order`` is that truth (built by
        # ``block_order.resolve_message_orders``); None means "no truth for
        # this message", and then nothing is declared (宁缺勿假). Tools also
        # keep the legacy tool-only ordinal in ``block_index``.
        for block in message_tool_blocks(message):
            if block.block_type == "tool_use" and block_order is not None:
                order_index = block_order.index_for("tool", block.tool_use_id)
                if order_index is not None:
                    block = replace(
                        block,
                        content_block_index=order_index,
                        content_block_index_source="message",
                    )
            if block.block_type == "tool_result":
                # The SDK history surface reconstructs SessionMessage without
                # the transcript's toolUseResult; the raw scan keeps the Read
                # `file` metadata so a sync rebuild cannot strip the flag the
                # live row published (2026-11-02). Live input requests answer
                # through the connector, so their structured result is noted
                # here too (AskUserQuestion answers, 2026-11-20). Merge into
                # whatever the frame carried: the live stream may set an
                # empty/partial `tool_use_result`, which used to skip this.
                raw_metadata = self._tool_result_metadata.get(block.tool_use_id)
                live_metadata = self._live_tool_result_metadata.get(block.tool_use_id)
                if raw_metadata is not None or live_metadata is not None:
                    merged = dict(block.tool_result_metadata or {})
                    if raw_metadata is not None:
                        merged.update(raw_metadata)
                    if live_metadata is not None:
                        merged.update(live_metadata)
                    block = replace(block, tool_result_metadata=merged)
            if block.block_type == "tool_use" and is_hidden_tool_name(block.tool_name):
                self._hidden_tool_use_ids.add(block.tool_use_id)
                continue
            if block.block_type == "tool_use":
                # The resume lineage is recorded before visibility is decided,
                # so a hidden SendMessage still contributes its alias while its
                # own row stays exactly as visible (or hidden) as before.
                self._record_send_message(block)
            if (
                block.block_type == "tool_result"
                and block.tool_use_id in self._hidden_tool_use_ids
            ):
                continue
            if block.block_type == "tool_use" and usage is not None:
                block = replace(block, usage=usage)
            items.append(self.tool_item(session=session, turn_id=turn_id, block=block))
        return tuple(items)

    def system_items_for_message(
        self,
        session: ClaudeSession,
        turn_id: str,
        message: Any,
        event: str,
        reasoning_revision: int | None = None,
        *,
        block_order: MessageBlockOrder | None = None,
    ) -> tuple[RuntimeTimelineItem, ...]:
        items: list[RuntimeTimelineItem] = []
        native_message_id = message_id(message)
        # The frame's per-call usage for its reasoning rows: this projection
        # republishes the row the stream already wrote (same stable id), and
        # the later write must not strip the usage that row carries.
        reasoning_usage = enrich_usage(
            message_usage(message),
            model=message_model(message),
            probe=session.context_probe,
        )
        for block in message_system_blocks(message):
            if (
                block.block_type in REASONING_BLOCK_TYPES
                and not _reasoning_block_is_displayable(block)
            ):
                # The empty-reasoning shape the affected model channel emits:
                # a thinking block carrying only its signature (9 of 49 blocks
                # in the reported session, 2026-10-05), or a redacted_thinking
                # with nothing readable. Published, it renders as a bare,
                # un-expandable 「推理」 dead row with no body, so it is never
                # projected — the same invariant the streaming path keeps
                # (`stream.py::_thinking_partial_item` drops empty text before
                # `reasoning_item`). All three routes share this projector
                # (live subagent frames, the turn-end projection, the history
                # import), and the client gate additionally hides rows already
                # persisted by older connectors.
                continue
            item_id = stable_system_item_id(
                session=session,
                turn_id=turn_id,
                native_message_id=native_message_id,
                block=block,
            )
            order_seq = self._order_by_id.get(item_id)
            if order_seq is None:
                order_seq = self._next_order_seq
                self._next_order_seq += 1
                self._order_by_id[item_id] = order_seq
            content = _system_content(
                block,
                usage=(
                    reasoning_usage
                    if block.block_type in REASONING_BLOCK_TYPES
                    else None
                ),
            )
            revision = (
                reasoning_revision
                if reasoning_revision is not None
                and block.block_type in REASONING_BLOCK_TYPES
                else 1
            )
            # Only a thinking block has an absolute index in the message's
            # content array, and only the message's own ledger may provide it
            # (pp 2026-11-20). Error/system blocks declare nothing.
            block_order_index: int | None = None
            if block_order is not None and block.block_type in REASONING_BLOCK_TYPES:
                block_order_index = block_order.index_for(
                    "thinking",
                    thinking_key(
                        (block.metadata or {}).get("signature"), block.text
                    ),
                )
            items.append(
                SystemTimelineItem(
                    id=item_id,
                    type="system",
                    status="failed" if block.block_type == "error" else "done",
                    role="system",
                    turn_id=turn_id,
                    content=content,
                    source=TimelineSource(
                        runtime="claude",
                        external_session_id=session.external_session_id,
                        turn_id=turn_id,
                        native_item_id=native_message_id,
                        native_item_type=block.block_type,
                        event=event,
                        derived_key=block.block_type,
                        content_block_index=block_order_index,
                        content_block_index_source=(
                            "message" if block_order_index is not None else None
                        ),
                    ),
                    revision=revision,
                ).to_platform_item(session_id=session.session_id, order_seq=order_seq)
            )
        return tuple(items)

    def reasoning_item(
        self,
        session: ClaudeSession,
        turn_id: str,
        *,
        native_message_id: str,
        block_index: int,
        text: str,
        status: str,
        revision: int,
        usage: Mapping[str, Any] | None = None,
        usage_model: str | None = None,
    ) -> RuntimeTimelineItem:
        """Project one streaming thinking block as a reasoning system item.

        Shares stable_system_item_id with the finished-message projection, so
        the live item, the turn-end item and history converge on one row.
        Callers must not pass empty text: an empty reasoning block is never
        published (the stream guard in `stream.py` answers the same question),
        and `system_items_for_message` drops the same shape on the other
        routes.

        `usage` stamps the per-call usage the row's message reported, so the
        first item a turn streams already carries the turn's measurement (a
        thinking block precedes any text on the wire).
        """

        block = ClaudeSystemBlock(
            block_type="thinking",
            block_index=block_index,
            text=text,
        )
        item_id = stable_system_item_id(
            session=session,
            turn_id=turn_id,
            native_message_id=native_message_id,
            block=block,
        )
        order_seq = self.order_seq_for(item_id)
        metadata: dict[str, Any] = {"blockType": "thinking"}
        if usage:
            metadata["usage"] = enrich_usage(
                usage,
                model=usage_model,
                probe=session.context_probe,
            )
        return SystemTimelineItem(
            id=item_id,
            type="system",
            status=status,  # type: ignore[arg-type]
            role="system",
            turn_id=turn_id,
            content=ReasoningSystemContent(
                text=text,
                metadata=metadata,
            ),
            source=TimelineSource(
                runtime="claude",
                external_session_id=session.external_session_id,
                turn_id=turn_id,
                native_item_id=native_message_id,
                native_item_type="thinking",
                event="claude.turn.system",
                derived_key="thinking",
                content_block_index=block_index,
            ),
            revision=revision,
        ).to_platform_item(session_id=session.session_id, order_seq=order_seq)

    def missing_history_tool_result_items(
        self,
        session: ClaudeSession,
        interrupted_turns: set[str] | None = None,
    ) -> tuple[RuntimeTimelineItem, ...]:
        """Mint the terminal row for calls whose result never reached history.

        A user stop discards the CLI's aborted `tool_result` frame, so a
        stopped turn's call has no result to read. Minting it as a success
        republished the live ``failed`` row as ``done`` on every resync — the
        interrupted row's warning mark vanished and the row looked alive again
        (device 2026-11-14). A stopped turn's missing result *is* the stop.
        """

        stopped = interrupted_turns or set()
        items: list[RuntimeTimelineItem] = []
        for pending in tuple(self._tool_calls.values()):
            items.append(
                self.tool_item(
                    session=session,
                    turn_id=pending.turn_id,
                    block=ClaudeToolBlock(
                        block_type="tool_result",
                        tool_use_id=pending.block.tool_use_id,
                        tool_result="No tool result was recorded in Claude history.",
                        is_synthetic=True,
                        is_error=pending.turn_id in stopped,
                    ),
                )
            )
        return tuple(items)

    def _assign_block_index(self, block: ClaudeToolBlock) -> ClaudeToolBlock:
        """Return ``block`` stamped with its in-message tool index (tool_use).

        A tool row must declare where its call sits inside its assistant
        message so the server can order a message's tool rows by truth rather
        than arrival time (``source.blockIndex``). The engine streams one
        content block per frame, so the frame's own ``content`` index is always
        0 and cannot carry that truth; the engine does emit a message's
        ``tool_use`` blocks in model order, one frame each, so the running
        count of ``tool_use`` blocks for a message id *is* the model order.

        The count is taken once per call: ``_block_index_by_tool_use`` keys the
        id so a re-projected frame (the same call published again) and the
        later ``tool_result`` rebuild — which recovers the block from the
        pending call via ``_tool_calls`` — both reuse the index already
        assigned. A call with no message id cannot be ordered against siblings;
        it is returned unchanged (declares nothing — 宁缺勿假).
        """

        message = block.native_message_id
        if message is None:
            return block
        remembered = self._block_index_by_tool_use.get(block.tool_use_id)
        if remembered is None:
            remembered = self._tool_index_by_message.get(message, 0)
            self._tool_index_by_message[message] = remembered + 1
            self._block_index_by_tool_use[block.tool_use_id] = remembered
        return replace(block, block_index=remembered)

    def tool_item(
        self,
        session: ClaudeSession,
        turn_id: str,
        block: ClaudeToolBlock,
    ) -> RuntimeTimelineItem:
        item_id = stable_tool_item_id(session, block.tool_use_id)
        order_seq = self.order_seq_for(item_id)

        if block.block_type == "tool_result":
            pending = self._tool_calls.pop(item_id, None)
            if pending is None:
                pending = self._tool_call_lookup.get(block.tool_use_id)
            call = pending.block if pending is not None else None
            item_turn_id = pending.turn_id if pending is not None else turn_id
            # The pending call knows the parent; an orphaned result frame can
            # still name its own parent (subagent tool results at silence).
            parent_item_id = _parent_tool_item_id(session, call)
            if parent_item_id is None and call is None:
                parent_item_id = _parent_tool_item_id(session, block)
            content = _tool_result_content(block, call, parent_item_id)
            status = "failed" if block.is_error else "done"
            # The in-message position comes from the call this result closes:
            # the tool_use frame recorded it, and a row first materialised by
            # its result (the running frame never persisted) must still declare
            # it. A result with no recoverable call declares nothing.
            if call is not None:
                block = replace(
                    block,
                    block_index=call.block_index,
                    native_message_id=call.native_message_id,
                    content_block_index=call.content_block_index,
                    content_block_index_source=call.content_block_index_source,
                )
            if (
                call is not None
                and call.tool_name == "Agent"
                and is_async_agent_receipt(
                    block.tool_result_metadata, _result_text(block.tool_result)
                )
            ):
                # L2: the async launch receipt is metadata, not an outcome —
                # the card keeps running until task_updated/task_notification
                # closes it. Foreground (sync) calls still land done here.
                # The body is passed alongside the metadata because a
                # dispatch made inside a subagent's sidechain carries no
                # toolUseResult at all (2026-10-05 findings §A).
                status = "running"
        else:
            # The tool_use frame: assign this call its in-message index. The
            # engine emits one block per frame in model order, so the running
            # count of tool_use blocks seen for this message id *is* the model
            # order the server sorts a message's tool rows by. Assigned once
            # per call: a re-projected frame (or a result that later rebuilds
            # the row from the pending call) keeps the index it already holds.
            block = self._assign_block_index(block)
            self._tool_calls[item_id] = ClaudePendingToolCall(
                block=block, turn_id=turn_id
            )
            item_turn_id = turn_id
            content = _tool_call_content(
                block,
                parent_item_id=_parent_tool_item_id(session, block),
            )
            status = "running"

        if isinstance(content, AgentCallToolContent):
            status, content = self._fold_agent_card(
                item_id,
                item_turn_id,
                status,
                content,
                session_id=session.session_id,
                tool_use_id=block.tool_use_id,
                native_message_id=block.native_message_id,
                block_index=block.block_index,
                content_block_index=block.content_block_index,
                content_block_index_source=block.content_block_index_source,
            )
            self._learn_agent_lineage(content, tool_use_id=block.tool_use_id)
            if status in AGENT_CARD_TERMINAL_STATUSES and has_running_agent_tasks(
                content
            ):
                # I1: a *started* task means the card is not finished. The
                # wire frames above can classify a launch as an outcome (the
                # sidechain receipt carries no metadata to tell them apart),
                # and `resolve_agent_card_status` keeps the first terminal
                # status — so unstick it here, on the item and on the card,
                # which also heals a status a wrong frame already pinned.
                #
                # Narrowed to `running` with the A3 batch (red team F-D): the
                # `async_launched` receipt is a launch report, not proof a
                # task exists, and vouching for it here would reopen a card
                # the stop's sweep just judged (the late aborted receipt is
                # exactly the frame a stop races). A spared call that really
                # starts re-opens the card through the task_started fold
                # clamp; running is the one entry that vouches for a task.
                status = "running"
                self._agent_cards[item_id].status = "running"

        return ToolTimelineItem(
            id=item_id,
            type="tool",
            status=status,  # type: ignore[arg-type]
            role="tool",
            turn_id=item_turn_id,
            content=content,
            source=TimelineSource(
                runtime="claude",
                external_session_id=session.external_session_id,
                turn_id=item_turn_id,
                native_item_id=block.tool_use_id,
                native_item_type=block.block_type,
                event=f"claude.{block.block_type}",
                native_message_id=block.native_message_id,
                block_index=block.block_index,
                content_block_index=block.content_block_index,
                content_block_index_source=block.content_block_index_source,
            ),
        ).to_platform_item(session_id=session.session_id, order_seq=order_seq)

    def _fold_agent_card(
        self,
        item_id: str,
        turn_id: str,
        status: str,
        content: AgentCallToolContent,
        *,
        session_id: str,
        tool_use_id: str,
        native_message_id: str | None = None,
        block_index: int | None = None,
        content_block_index: int | None = None,
        content_block_index_source: str | None = None,
    ) -> tuple[str, AgentCallToolContent]:
        """Remember one wire-projected Agent card and merge live task state.

        The card's two writers — the dispatch/receipt frames projected here
        and the task events folded by ``fold_agent_task_event`` — consume the
        same stream through different queues, so either can land first.
        Keeping this wire content and the event overlay apart makes every
        publication convergent, and the resolved status keeps the most final
        one (the terminal closure is idempotent).

        ``native_message_id``/``block_index`` record the dispatch frame's
        in-message position on the card so every later fold that rebuilds the
        tool row can republish it. They are written only when non-None: the
        frames that fold here without one (the receipt projection, a task-event
        mint) must not erase the position an earlier dispatch frame learned —
        a ``None`` from a position-less frame never overwrites a known value.
        """

        card = self._agent_card(item_id)
        card.turn_id = turn_id
        card.content = content
        card.session_id = session_id
        card.tool_use_id = tool_use_id
        if native_message_id is not None:
            card.native_message_id = native_message_id
        if block_index is not None:
            card.block_index = block_index
        if content_block_index is not None:
            card.content_block_index = content_block_index
            card.content_block_index_source = content_block_index_source
        card.status = resolve_agent_card_status(card.status, status)
        return card.status, card.overlay.apply(content)

    def _agent_card(self, item_id: str) -> ClaudeAgentCallCard:
        """The card for one item id, minted with its launch stamp when new.

        The stamp is the wall clock at first sight — the dispatch frame — and
        is only ever set once, so a later fold or projection cannot move a
        card's launch time (F5).
        """

        card = self._agent_cards.get(item_id)
        if card is None:
            card = ClaudeAgentCallCard(launched_at=self._clock())
            self._agent_cards[item_id] = card
        return card

    def _learn_agent_lineage(
        self,
        content: AgentCallToolContent,
        *,
        tool_use_id: str,
    ) -> None:
        """Record the task id(s) an Agent call card is bound to (R4 join).

        An Agent card learns its task ids two ways: from the dispatch input
        (nothing) and from whoever writes the receipt — the launch receipt
        stamps ``content.agentId`` and the terminal overlay carries the
        ``agents`` map keyed by task id. Learning them here, beside the one
        place the card is minted, means the alias resolver has the same map the
        card itself is keyed by, whichever event landed first.
        """

        if content.agent_id:
            self._task_roots.setdefault(content.agent_id, set()).add(tool_use_id)
        for agent_id in content.agents:
            if isinstance(agent_id, str) and agent_id:
                self._task_roots.setdefault(agent_id, set()).add(tool_use_id)

    def _record_send_message(self, block: ClaudeToolBlock) -> None:
        """Learn one SendMessage resume alias without minting a visible card.

        The SendMessage tool_use frame is bookkeeping for the resume lineage,
        not a card of its own: its ``input.to`` names the task it resumes, and
        the tool_use id is the alias later frames key on. The frame itself is
        returned to the caller to project (visibility unchanged) — this only
        keeps a note of the join, and never publishes anything.
        """

        target = send_message_target(block.tool_name, block.tool_input)
        if target is not None:
            self._send_to_task[block.tool_use_id] = target

    def fold_agent_task_event(
        self,
        session: ClaudeSession,
        *,
        tool_use_id: str,
        overlay: ClaudeAgentTaskOverlay,
        status: str | None,
        base: AgentCallToolContent | None = None,
        turn_id: str | None = None,
    ) -> RuntimeTimelineItem:
        """Fold one task event into its Agent card and return the item to publish.

        The item keeps the card's stable id and order slot, so every fold
        upserts the one card the dispatch minted, and a projection that
        arrives later republishes the same base with this same overlay.

        ``base``/``turn_id`` are the import path's additions: its sync window
        is a suffix of the transcript, so the dispatch frame can sit outside
        it. A card already minted in-window always wins; otherwise the fold
        publishes the dispatch shape its caller rebuilt from the history
        lookup, so a dispatch-less window still opens the right card.

        A ``tool_use_id`` that is a SendMessage resume alias is redirected to
        the task's original dispatch card (R4, subagent-status-truth-tasks
        §3.3): the resumed task's lifecycle frames and notification arrive
        keyed on the SendMessage call, and folding them onto the dispatch card
        keeps one card per task. The id only moves when the lineage resolves
        to a single root — in-process first, then from the engine's persisted
        transcript (T1 A) — and otherwise it is left exactly as it came
        (fail-closed), so an unlearned alias behaves as it does today.

        This is the single-item entry point every existing caller uses; it
        returns the canonical card's item only. ``fold_agent_task_items`` is
        the sibling-aware form a caller publishes from when it can honour the
        same-task terminal invariant (T1 B) — its first item is this same
        canonical item.
        """

        return self.fold_agent_task_items(
            session,
            tool_use_id=tool_use_id,
            overlay=overlay,
            status=status,
            base=base,
            turn_id=turn_id,
        )[0]

    def fold_agent_task_items(
        self,
        session: ClaudeSession,
        *,
        tool_use_id: str,
        overlay: ClaudeAgentTaskOverlay,
        status: str | None,
        base: AgentCallToolContent | None = None,
        turn_id: str | None = None,
    ) -> tuple[RuntimeTimelineItem, ...]:
        """Fold one task event and settle every derived card of the same task.

        The first item is the canonical card, exactly the item
        ``fold_agent_task_event`` has always returned. The rest are the
        sibling cards this fold's verdict must reach (T1 B, G2): when the fold
        lands a terminal status — or reopens the card to running — the same
        verdict is synchronised onto every other id the same task can live
        under:

        * the dispatch roots the evidence knows (the in-process ``task_roots``
          and the raw scan's ``dispatch_roots``), and
        * every alias key mapping to the task (the in-process
          ``send_to_task`` reverse lookup and the scan's ``send_aliases``).

        A sibling is folded only when it can honestly be moved: a card the
        projector or the session's timeline already holds is moved only if its
        status is weaker than the verdict (a terminal status is sticky —
        ``resolve_agent_card_status`` never walks one backwards), or when the
        verdict is a strictly later engine terminal than the time the sibling
        recorded for its closure (F4b's time order, the one exception to
        stickiness); a sibling with no local card is published only when the
        evidence names it as an engine-recorded dispatch root, never for an
        alias key whose card was never seen — fabricating a card out of an
        alias id is exactly the twin this invariant exists to prevent. Folds
        are idempotent upserts, so a repeat publishes nothing new.

        Failures are not hidden here: this is pure state work on the fold path
        and any exception propagates to the caller's own guard, exactly as it
        did before.
        """

        resolved = self._resolve_agent_card_target(session, tool_use_id)
        canonical = resolved or tool_use_id
        item, reopened = self._fold_agent_task_card(
            session,
            tool_use_id=canonical,
            overlay=overlay,
            status=status,
            base=base,
            turn_id=turn_id,
        )
        card = self._agent_cards[item.id]
        verdict = card.status
        if verdict not in AGENT_CARD_TERMINAL_STATUSES and not reopened:
            # Ordinary running folds have no invariant to spread; the sibling
            # walk (and the scan it may read) is reserved for the verdicts.
            return (item,)
        items = [item]
        for sibling_id, is_root in self._derived_agent_card_ids(
            session,
            task_ids=_fold_task_ids(overlay),
            canonical=canonical,
        ):
            sibling = self._fold_sibling_agent_card(
                session,
                tool_use_id=sibling_id,
                overlay=overlay,
                verdict=verdict,
                turn_id=card.turn_id,
                is_root=is_root,
            )
            if sibling is not None:
                items.append(sibling)
        return tuple(items)

    def _resolve_agent_card_target(
        self,
        session: ClaudeSession,
        tool_use_id: str,
    ) -> str | None:
        """The card id a resumed task's frames belong on, or ``None``.

        The persistence fallback chain (T1 A-2), consulted only where
        ``resolve_resume_alias`` — the hot in-process join, whose fail-closed
        semantics are deliberately unchanged — returns ``None``:

        1. the in-process maps, exactly as before;
        2. the raw scan's persisted join (``send_aliases`` -> a single
           ``dispatch_roots`` entry, whose root the scan verified as a
           dispatch call — red team F3: an unverified id, e.g. a quoting tool
           result's Bash id, is refused exactly like no root at all);
        3. the session's projected timeline, for the case where the scan knows
           the alias's task but no receipt row pins its root: the unique Agent
           card naming that task whose own id is not an alias key is the root.

        A hit from (2)/(3) backfills both in-process maps, so one persisted
        resolution serves every later frame of the same task from the hot
        path. All steps keep the existing shape rules — single root, no
        self-reference — and a chain that finds nothing returns ``None``,
        which leaves the caller exactly as fail-closed as today.
        """

        resolved = resolve_resume_alias(
            tool_use_id,
            send_to_task=self._send_to_task,
            task_roots=self._task_roots,
        )
        if resolved is not None:
            return self._accept_card_target(session, resolved)
        scan = self._session_raw_scan(session)
        from_scan = resolve_resume_alias_from_scan(
            tool_use_id,
            send_aliases=scan.send_aliases if scan is not None else None,
            dispatch_roots=scan.dispatch_roots if scan is not None else None,
            verified_dispatch_ids=(
                scan.verified_dispatch_ids if scan is not None else frozenset()
            ),
        )
        if from_scan is not None:
            task_id, root = from_scan
            root = self._accept_card_target(session, root)
            if root is not None:
                self._backfill_agent_lineage(tool_use_id, task_id, root)
                return root
            # A contradicted root is refused exactly like an absent one; the
            # timeline step below still gets its chance.
        task_id = (
            scan.send_aliases.get(tool_use_id) if scan is not None else None
        ) or self._send_to_task.get(tool_use_id)
        if task_id is None:
            return None
        alias_keys = set(self._send_to_task)
        if scan is not None:
            alias_keys.update(scan.send_aliases)
        root = resolve_task_card_from_timeline(
            task_id=task_id,
            timeline_items=session.timeline_items,
            alias_keys=alias_keys,
            exclude=tool_use_id,
        )
        root = self._accept_card_target(session, root)
        if root is None:
            return None
        self._backfill_agent_lineage(tool_use_id, task_id, root)
        return root

    def _accept_card_target(
        self,
        session: ClaudeSession,
        target: str | None,
    ) -> str | None:
        """Refuse a resolved target the session's own timeline contradicts.

        Red team F2/F3 defense in depth: card ids and ordinary tool-row ids
        share one ``stable_tool_item_id`` space. If the id a resolution wants
        to use is already *published* as a non-agent tool row, the evidence
        contradicts itself — the claim says "dispatch call", the timeline says
        "Bash row" — and the resolution is refused (fail-closed) rather than
        folding an agent verdict over a real tool item. An id with no
        published row, or one published as an agent card, passes untouched.
        """

        if target is None:
            return None
        published = session.timeline_items.get(stable_tool_item_id(session, target))
        if published is not None and not _is_agent_call_item(published):
            return None
        return target

    def _backfill_agent_lineage(
        self,
        alias_id: str,
        task_id: str,
        root: str,
    ) -> None:
        """Warm the in-process join maps with a persisted resolution (T1 A-2).

        ``setdefault``/``add`` keep the maps monotone: a wart learned from a
        live frame is never overwritten, and an added root that makes a task
        ambiguous simply fails the single-root check the next time — the one
        direction that is safe to err in.
        """

        self._send_to_task.setdefault(alias_id, task_id)
        self._task_roots.setdefault(task_id, set()).add(root)

    def _derived_agent_card_ids(
        self,
        session: ClaudeSession,
        *,
        task_ids: tuple[str, ...],
        canonical: str,
    ) -> tuple[tuple[str, bool], ...]:
        """Every other card id this fold's verdict may have to reach (T1 B).

        Returns ``(id, is_root)`` pairs, deterministically ordered. ``is_root``
        marks ids the evidence names as engine dispatch roots — the only ids
        eligible to be published without a local card. The canonical id is
        excluded: it is this fold's own target, not a sibling.

        ``is_root`` is provenance-tight (red team F2): a scan root counts only
        when the scan's own ``verified_dispatch_ids`` witnesses it as an
        assistant row's ``DISPATCH_TOOL_NAME`` call. A mapping entry without
        that witness (a polluted or hand-built scan, a Bash id that merely
        quoted a receipt) is not evidence of anything and is dropped here —
        it must never be minted as an agent card, least of all at an id the
        same transcript already uses for an ordinary tool row. In-process
        roots need no such check: ``_learn_agent_lineage`` only ever learns
        them from projected ``AgentCallToolContent``, whose own gate is the
        same ``tool_name == "Agent"``.
        """

        derived: dict[str, bool] = {}
        scan = self._session_raw_scan(session)
        verified = (
            scan.verified_dispatch_ids if scan is not None else frozenset()
        )
        for task_id in task_ids:
            for root in self._task_roots.get(task_id, ()):
                derived[root] = True
            if scan is not None:
                for root in scan.dispatch_roots.get(task_id, ()):
                    if root in verified:
                        derived[root] = True
            for alias, mapped in self._send_to_task.items():
                if mapped == task_id:
                    # An alias never outranks a root if the id is somehow both.
                    derived.setdefault(alias, False)
            if scan is not None:
                for alias, mapped in scan.send_aliases.items():
                    if mapped == task_id:
                        derived.setdefault(alias, False)
        derived.pop(canonical, None)
        return tuple(sorted(derived.items()))

    def _fold_sibling_agent_card(
        self,
        session: ClaudeSession,
        *,
        tool_use_id: str,
        overlay: ClaudeAgentTaskOverlay,
        verdict: str,
        turn_id: str | None,
        is_root: bool,
    ) -> RuntimeTimelineItem | None:
        """Synchronise the canonical verdict onto one sibling id, or skip it.

        Skip rules (T1 B): a sibling whose local status is not weaker than the
        verdict is left untouched — a terminal status must never be walked
        backwards, and an equal one is the idempotent no-op; a sibling with no
        local card votes for itself only with ``is_root`` evidence, which by
        the time it gets here is provenance-tight (see
        ``_derived_agent_card_ids``).

        The mint path carries one more guard on top (red team F2/F3): an id
        the session's timeline already holds as a *non-agent* tool row is
        refused on every path, even with root evidence. Card ids and tool-row
        ids share the ``stable_tool_item_id`` space, so folding an agent
        verdict — or minting an agent card — over an ordinary tool item would
        replace a real Bash/Read row with a phantom agent card; and no
        legitimate dispatch root is ever an id some other tool call owns.

        One exception to the terminal stickiness, F4b's time order: a sibling
        that *is* terminal still moves when the verdict is a strictly later
        engine terminal than the time that sibling recorded — the same rule
        the canonical card obeys, so one task's cards cannot diverge on a
        superseded frame.
        """

        item_id = stable_tool_item_id(session, tool_use_id)
        card = self._agent_cards.get(item_id)
        published = session.timeline_items.get(item_id)
        if card is None and published is not None and not _is_agent_call_item(
            published
        ):
            return None
        current = (
            card.status
            if card is not None
            else (published.status if published is not None else None)
        )
        if current is None:
            if not is_root:
                return None
        elif resolve_agent_card_status(
            current, verdict
        ) == current and not _terminal_time_order_override(
            previous_status=current,
            previous_time_ms=_recorded_closure_time_ms(card, published),
            incoming_status=verdict,
            incoming_time_ms=overlay.end_time,
        ):
            return None
        sibling, _ = self._fold_agent_task_card(
            session,
            tool_use_id=tool_use_id,
            overlay=overlay,
            status=verdict,
            base=None,
            turn_id=turn_id,
        )
        return sibling

    def _fold_agent_task_card(
        self,
        session: ClaudeSession,
        *,
        tool_use_id: str,
        overlay: ClaudeAgentTaskOverlay,
        status: str | None,
        base: AgentCallToolContent | None,
        turn_id: str | None,
    ) -> tuple[RuntimeTimelineItem, bool]:
        """Fold one event onto one card id; the shared body of every fold.

        Returns the item to publish and whether the I-G2 clamp re-opened the
        card (a terminal card a *started* task claimed), which the caller
        treats as a verdict to spread like a terminal one.

        F4b time order (``alias-durability-tasks.md`` rt2): a terminal fold
        onto an already-terminal card may replace it only when the incoming
        engine verdict is *strictly later* than the time the card recorded
        (``overlay.end_time`` — an evidence closure's notice/file time, or an
        earlier event's own end). Time order is the outer arbitration; the
        same-instant ordering stays with ``closure_rank`` (interrupted beats
        done) and with the sticky rules of ``resolve_agent_card_status`` — the
        two layers cannot disagree, because this only moves a card onto a
        strictly newer engine verdict and never re-ranks a tie. A card closed
        without an engine time — above all the stop path's subjective
        ``stoppedWithoutTask`` judgment — has nothing to be ordered against
        and keeps its stickiness: a late-but-older completed notice can never
        flip a closed interrupted card (the stop-race defense), and the wire
        clamp on a *started* task remains that card's reopening path.
        """

        item_id = stable_tool_item_id(session, tool_use_id)
        order_seq = self.order_seq_for(item_id)
        card = self._agent_card(item_id)
        if card.turn_id is None and turn_id is None:
            # A task event can fold before the dispatch frame mints the card
            # (the two queues consume one stream). The lookup already carries
            # the dispatch message's turn id, so the card never starts life
            # keyless: a keyless card row lets a later history fold stamp a
            # different turn, and the client flushes a step run on every
            # declared turn change — the card then splits out as its own
            # one-line row and the footer bucket splits with it (the
            # b1259/b1278 class; pp 2026-11-18 分组三行).
            pending = self._tool_calls.get(item_id) or self._tool_call_lookup.get(
                tool_use_id
            )
            if pending is not None:
                turn_id = pending.turn_id
        if card.turn_id is None and turn_id is not None:
            card.turn_id = turn_id
        previous_status = card.status
        previous_time_ms = card.overlay.end_time
        card.overlay.merge(overlay)
        card.session_id = session.session_id
        card.tool_use_id = tool_use_id
        override = _terminal_time_order_override(
            previous_status=previous_status,
            previous_time_ms=previous_time_ms,
            incoming_status=status,
            incoming_time_ms=overlay.end_time,
        )
        card.status = (
            status if override else resolve_agent_card_status(previous_status, status)
        )
        if (
            previous_status in AGENT_CARD_TERMINAL_STATUSES
            and previous_time_ms is not None
            and overlay.end_time is not None
            and overlay.end_time <= previous_time_ms
        ):
            # F4b provenance: a same-instant or older engine terminal must not
            # rewrite the end time the card recorded for its closure either —
            # the status is sticky above, and the time it ended with stays
            # sticky with it. (The merge is last-write-wins by design for the
            # running-to-terminal transition and for strictly newer verdicts;
            # only a superseded frame is refused here.)
            card.overlay.end_time = previous_time_ms
        resolved_base = card.content or base or card.overlay.synthesized_call(
            tool_use_id
        )
        content = card.overlay.apply(resolved_base)
        reopened = False
        if card.status in AGENT_CARD_TERMINAL_STATUSES and has_running_agent_tasks(
            content
        ):
            # I-G2 (ghost-card-findings §5.1, narrowed by red team F-D): a
            # *started* task outranks a terminal fold. The stop-path sweep
            # judges open cards at a stop, and a spared dispatch can start
            # after that judgment (the preserve edge); this clamp is what
            # turns the card back to running instead of leaving "card says
            # interrupted, agent runs". The `async_launched` receipt does not
            # trigger it — a receipt proves a launch was reported, not that a
            # task exists, and vouching for it would strand the S3 ghost.
            card.status = "running"
            reopened = True
        return (
            ToolTimelineItem(
                id=item_id,
                type="tool",
                status=card.status,  # type: ignore[arg-type]
                role="tool",
                turn_id=card.turn_id,
                content=content,
                source=TimelineSource(
                    runtime="claude",
                    external_session_id=session.external_session_id,
                    turn_id=card.turn_id,
                    native_item_id=tool_use_id,
                    native_item_type="tool_use",
                    event="claude.agent.task",
                    native_message_id=card.native_message_id,
                    block_index=card.block_index,
                    content_block_index=card.content_block_index,
                    content_block_index_source=card.content_block_index_source,
                ),
            ).to_platform_item(session_id=session.session_id, order_seq=order_seq),
            reopened,
        )

    def _session_raw_scan(self, session: ClaudeSession) -> RawTranscriptScan | None:
        """The session's raw transcript scan, through the injectable seam.

        Best-effort by contract: an unreadable transcript is not evidence and
        must leave the fold exactly as fail-closed as it was, so any failure
        logs and returns ``None``.
        """

        provider = self._raw_scan_provider or _read_session_raw_scan
        try:
            return provider(session)
        except Exception:  # noqa: BLE001
            logger.exception(
                "Claude projector raw transcript scan failed session_id={}",
                session.session_id,
            )
            return None

    def close_open_agent_cards(
        self,
        session: ClaudeSession,
        *,
        oracle: Any | None = None,
        terminal_events: Mapping[str, Sequence[tuple[int | None, Any]]] | None = None,
        receipt_ages: Mapping[str, float] | None = None,
        attached_task_ids: frozenset[str] | None = None,
        live_task_ids: frozenset[str] | None = None,
        scan_cards: Sequence[ClaudeAgentCallCard] = (),
        now_ms: int | None = None,
    ) -> tuple[RuntimeTimelineItem, ...]:
        """Judge every open Agent card of this session against engine evidence.

        Two closures live here and they are deliberately different.

        The dispatch-window ghost (I-G1, `ghost-card-findings.md` §5.1): a
        dispatch aborted inside its dispatch window has no task to close it —
        the CLI never created one — and the single frame that could (the
        aborted call's tool_result) is discarded by the stop's own release.
        Nothing else ever re-projects that card, so the stop is the last moment
        that can judge it; open cards with no live task fold to ``interrupted``.

        The evidence closure (R1/R2, `subagent-status-truth-tasks.md`): a task
        whose terminal notice the SDK message view never carried (R1), or one
        the host process was killed under so the CLI emitted no terminal event
        at all (R2), has no wire frame left to close it. When an ``oracle`` is
        supplied it is asked for the task's true state from its subagent
        transcript (terminal notice + silent file, a never-started launch, or a
        stale file) and its verdict is folded in, marked with the closure's
        provenance on ``content.metadata``.

        G3 (`.local-dev/subagent-alias-durability-tasks.md`): the evidence pass
        judges the **published** agent_call items too, not only the cards this
        process has minted (D1). A connector restart clears ``_agent_cards``
        while the restored timeline still carries every card the previous
        process published, so an in-memory-only traversal set can never reach
        the cards that stranded across the restart. Both passes also take the
        session's raw terminal notices (D2, ``terminal_events``) so a finished
        task closes with its own wire status instead of being judged from file
        silence alone. The stop path keeps its original in-memory traversal
        unchanged (D3).

        Open cards backed by a *started* task (a ``running`` entry, or an id
        the caller vouches for in ``live_task_ids``) are left alone (I-G2), and a
        card whose task starts after this ran is re-opened by the fold clamp in
        ``fold_agent_task_event`` — the sweep cannot lie about a live agent, and
        cannot strand a dead card. On the evidence path ``attached_task_ids``
        and ``live_task_ids`` are one exemption set: a task this connector is
        driving (a long tool call writes nothing for a while) is never closed
        on file silence, though a terminal notice — the engine's own word —
        still closes it (D3). The stop path is untouched by that merge.

        ``scan_cards`` are candidates the caller rebuilt from the raw transcript
        (2026-10-21, ``scan_agent_call_cards``) — the case the restored timeline
        cannot cover because the card never re-entered it (a restart after the
        session's last history sync) and the message view lost the dispatch to a
        compaction. They are ordinary open candidates from there: the oracle
        still has to justify every closure, and nothing is published when it
        declines.
        """

        events = terminal_events or {}
        ages = receipt_ages or {}
        attached = attached_task_ids or frozenset()
        live = live_task_ids or frozenset()
        items: list[RuntimeTimelineItem] = []
        for candidate in self._open_agent_card_candidates(
            session,
            include_published=oracle is not None,
            scan_cards=scan_cards,
        ):
            if oracle is None:
                item = self._stop_ghost_closure(session, candidate)
            else:
                item = self._evidence_closure(
                    session,
                    candidate,
                    oracle=oracle,
                    events=events,
                    ages=ages,
                    attached=attached,
                    live=live,
                    now_ms=now_ms,
                )
            if item is not None:
                items.append(item)
        return tuple(items)

    def _open_agent_card_candidates(
        self,
        session: ClaudeSession,
        *,
        include_published: bool,
        scan_cards: Sequence[ClaudeAgentCallCard] = (),
    ) -> tuple[_OpenAgentCardCandidate, ...]:
        """The open Agent cards of this session, from both surfaces (D1).

        The traversal set is ``_agent_cards`` ∪ the session's non-terminal
        published agent_call items. Deduplicated by item id with the stronger
        status winning — and a *terminal* published item shadows an open card
        of the same id, so a finished task is never walked backwards by a
        re-judgement from file silence. ``include_published`` is the evidence
        path's gate — the stop path iterates the process's own cards exactly
        as it always has (D3).

        ``scan_cards`` add the third surface: the raw transcript's own record
        of a dispatch whose card never re-entered the timeline. They come last
        and only for ids neither surface already holds — a card the projector
        or the restored timeline knows always outranks the rebuilt one.
        """

        candidates: dict[str, _OpenAgentCardCandidate] = {}
        published_items: dict[str, RuntimeTimelineItem] = {}
        # Every task either surface already speaks for. A rebuilt card is a
        # blind-spot filler, so a task the timeline or the registry knows —
        # under ANY id (an alias card names its task too) — is out of its
        # reach; otherwise one task could be closed twice under two ids.
        known_task_ids: set[str] = set()
        if include_published:
            for item_id, item in tuple(session.timeline_items.items()):
                content = item.content
                if item.type != "tool" or content.get("kind") != "agent_call":
                    continue
                published_items[item_id] = item
                _collect_agent_task_ids(content, known_task_ids)
                if item.status in AGENT_CARD_TERMINAL_STATUSES:
                    continue
                candidates[item_id] = _OpenAgentCardCandidate(
                    item_id=item_id,
                    card=None,
                    published=item,
                )
        for item_id, card in tuple(self._agent_cards.items()):
            if card.session_id != session.session_id:
                # One projector serves every session of the runtime.
                continue
            known_task_ids.update(card.overlay.agents)
            if card.content is not None:
                known_task_ids.update(card.content.agents)
            published = published_items.get(item_id)
            if published is not None:
                merged = resolve_agent_card_status(card.status, published.status)
                if merged in AGENT_CARD_TERMINAL_STATUSES:
                    # Stronger state on either surface: nothing left to judge.
                    candidates.pop(item_id, None)
                    continue
                candidates[item_id] = _OpenAgentCardCandidate(
                    item_id=item_id,
                    card=card,
                    published=published,
                )
                continue
            if card.status in AGENT_CARD_TERMINAL_STATUSES:
                continue
            candidates[item_id] = _OpenAgentCardCandidate(
                item_id=item_id,
                card=card,
                published=None,
            )
        if include_published:
            for card in scan_cards:
                if card.session_id != session.session_id or card.tool_use_id is None:
                    continue
                task_ids = set(card.content.agents) if card.content is not None else set()
                if task_ids & known_task_ids:
                    continue
                item_id = stable_tool_item_id(session, card.tool_use_id)
                if (
                    item_id in candidates
                    or item_id in self._agent_cards
                    or item_id in published_items
                ):
                    # A surface the runtime already holds is authoritative,
                    # terminal or not; the rebuilt card only fills a blind spot.
                    continue
                candidates[item_id] = _OpenAgentCardCandidate(
                    item_id=item_id,
                    card=card,
                    published=None,
                )
        return tuple(candidates.values())

    def _stop_ghost_closure(
        self,
        session: ClaudeSession,
        candidate: _OpenAgentCardCandidate,
    ) -> RuntimeTimelineItem | None:
        """The stop-path ghost judgment for one open card (I-G1).

        Unchanged from the original sweep — including its
        ``has_running_agent_tasks`` exemption — and deliberately blind to
        published-only candidates: the stop path's traversal set remains the
        process's own cards (D3), and the evidence pass is the surface that
        reaches everything else.
        """

        card = candidate.card
        if card is None:
            return None
        content = self._overlaid_card_content(card)
        if content is None:
            return None
        if has_running_agent_tasks(content):
            return None
        card.status = resolve_agent_card_status(card.status, "interrupted")
        closed_content = replace(
            content,
            metadata={
                **dict(content.metadata),
                "stoppedWithoutTask": True,
            },
        )
        return self._card_item(
            session,
            candidate.item_id,
            card,
            closed_content,
            event="claude.agent.stopped",
        )

    def _evidence_closure(
        self,
        session: ClaudeSession,
        candidate: _OpenAgentCardCandidate,
        *,
        oracle: Any,
        events: Mapping[str, Sequence[tuple[int | None, Any]]],
        ages: Mapping[str, float],
        attached: frozenset[str],
        live: frozenset[str],
        now_ms: int | None,
    ) -> RuntimeTimelineItem | None:
        """Engine-evidence judgment for one open candidate (R1/R2, G3).

        Every *open* task (a ``running`` or ``async_launched`` entry) must be
        judged before the candidate may be closed; a task the oracle cannot
        justify closing keeps the whole card open (red team F1/F6) — a running
        sibling must never be hidden by the closure of another task on the
        same card.

        Tasks the live transport still vouches for are *attached* rather than
        skipped (D3): ``attached`` only exempts the file-silence closures, so
        a live task's terminal notice — the engine's own word — still closes
        it, while its file silence alone never can.
        """

        card = candidate.card
        published = candidate.published
        if card is not None:
            content = self._overlaid_card_content(card)
            if content is None:
                return None
            agents: Mapping[str, Any] = content.agents
            launched_at = card.launched_at
        elif published is not None:
            # A card restored from the timeline after a restart: there is no
            # overlay to apply, the published content is the whole record, and
            # the receipt age must come from the caller (D2) — an item carries
            # no launch stamp.
            raw_agents = published.content.get("agents")
            agents = raw_agents if isinstance(raw_agents, Mapping) else {}
            launched_at = None
        else:  # pragma: no cover - candidates always carry one surface
            return None
        open_task_ids = open_agent_task_ids(agents)
        if not open_task_ids:
            # Every entry is status-less or unknown, yet the card is not
            # terminal: nothing vouches for liveness, so fall back to
            # judging the tasks nothing else would settle rather than
            # stranding the card forever (N3).
            open_task_ids = _fallback_task_ids(agents)
        if not open_task_ids:
            return None
        verdicts = self._card_evidence(
            oracle,
            task_ids=open_task_ids,
            session=session,
            events=events,
            ages=ages,
            attached=attached | live,
            launched_at=launched_at,
            now_ms=now_ms,
        )
        if len(verdicts) != len(open_task_ids):
            return None
        usage = _evidence_usage(session, open_task_ids)
        _, best = max(
            verdicts.items(),
            key=lambda item: (
                _closure_rank(
                    (
                        item[1].closure_status,
                        item[1].closed_by,
                        item[1].end_time_ms,
                        None,
                    )
                )
            ),
        )
        if card is not None:
            card.status = resolve_agent_card_status(card.status, best.closure_status)
            if best.end_time_ms is not None:
                card.overlay.end_time = best.end_time_ms
            if usage:
                content = replace(content, usage={**dict(content.usage), **usage})
            closed_content = self._apply_evidence_closure(
                content=content,
                card=card,
                agents=self._evidence_agents(content, verdicts),
                closed_by=best.closed_by,
                end_time_ms=best.end_time_ms,
            )
            return self._card_item(
                session,
                candidate.item_id,
                card,
                closed_content,
                event="claude.agent.closed",
            )
        assert published is not None
        new_status = resolve_agent_card_status(published.status, best.closure_status)
        new_content = _published_evidence_closed_content(
            published.content,
            verdicts=verdicts,
            closed_by=best.closed_by,
            end_time_ms=best.end_time_ms,
        )
        if usage:
            raw_usage = published.content.get("usage")
            new_content["usage"] = {
                **(dict(raw_usage) if isinstance(raw_usage, Mapping) else {}),
                **usage,
            }
        if new_status == published.status and dict(new_content) == dict(
            published.content
        ):
            return None
        return replace(
            published,
            status=new_status,
            content=new_content,
            content_hash=timeline_content_hash(
                item_type=published.type,  # type: ignore[arg-type]
                status=new_status,  # type: ignore[arg-type]
                role=published.role,  # type: ignore[arg-type]
                content=new_content,
            ),
        )

    def _overlaid_card_content(
        self,
        card: ClaudeAgentCallCard,
    ) -> AgentCallToolContent | None:
        """The card's content with its task overlay applied, or ``None``.

        A card minted by task events before its dispatch frame has no content
        of its own: with no agents it has nothing to say, and it cannot be
        re-based without its tool_use id.
        """

        base = card.content
        if base is None:
            if not card.overlay.agents or card.tool_use_id is None:
                return None
            base = card.overlay.synthesized_call(card.tool_use_id)
        return card.overlay.apply(base)

    def tool_use_id_for_task(
        self,
        session: ClaudeSession,
        task_id: str,
    ) -> str | None:
        """The dispatch tool_use id of the session's card that names ``task_id`` (F3).

        The reverse of the task_started binding (`agent_task_calls`): that
        binding is written only by a local_agent ``task_started`` carrying a
        tool id, so a terminal frame whose binding was never written — the
        missed/filtered start of zombie-agent-card §0 companion defect A —
        has no key. The card itself still knows the task: its agents map is
        keyed by task id, on either surface (the wire content or the task
        overlay a receipt-less mint carried). Traversal is insertion-ordered
        and the first card naming the task wins, matching the fold's
        canonical one-card-per-task semantics; a card without a dispatch id
        cannot host a fold and is skipped. No hit returns ``None`` and the
        caller stays exactly as silent as before (local_bash tasks have no
        card, so their frames remain unprojected — findings §8.11).
        """

        for item_id, card in tuple(self._agent_cards.items()):
            if card.session_id != session.session_id:
                # One projector serves every session of the runtime.
                continue
            if card.tool_use_id is None:
                continue
            content = self._overlaid_card_content(card)
            if content is None or task_id not in content.agents:
                continue
            return card.tool_use_id
        return None

    def _card_item(
        self,
        session: ClaudeSession,
        item_id: str,
        card: ClaudeAgentCallCard,
        content: AgentCallToolContent,
        *,
        event: str,
    ) -> RuntimeTimelineItem:
        # The marker keeps the judgment observable in the timeline (free
        # JSON), next to the terminal status the client renders from the
        # status field alone.
        return ToolTimelineItem(
            id=item_id,
            type="tool",
            status=card.status,  # type: ignore[arg-type]
            role="tool",
            turn_id=card.turn_id,
            content=content,
            source=TimelineSource(
                runtime="claude",
                external_session_id=session.external_session_id,
                turn_id=card.turn_id,
                native_item_id=card.tool_use_id,
                native_item_type="tool_use",
                event=event,
                native_message_id=card.native_message_id,
                block_index=card.block_index,
                content_block_index=card.content_block_index,
                content_block_index_source=card.content_block_index_source,
            ),
        ).to_platform_item(
            session_id=session.session_id,
            order_seq=self.order_seq_for(item_id),
        )

    def _card_evidence(
        self,
        oracle: Any | None,
        *,
        task_ids: frozenset[str],
        session: ClaudeSession,
        events: Mapping[str, Sequence[tuple[int | None, Any]]],
        ages: Mapping[str, float],
        attached: frozenset[str],
        launched_at: float | None,
        now_ms: int | None,
    ) -> dict[str, Any]:
        """The per-task evidence verdicts for one candidate.

        Returns one entry per task the oracle could judge; a task it declined
        (a fresh file, an attached process, a launch inside the grace) is
        simply absent, and the caller must then leave the whole card open.
        Evidence is never guessed.

        The receipt age comes from an explicit ``ages`` entry when the caller
        derived one (the sweep and the history path read it from the raw
        transcript); on the live path there is none, so the card's own launch
        stamp supplies it (F5) — without that, a never-started task could
        never be judged. A candidate restored from the timeline has no card
        and therefore no stamp: it rides the caller's receipt ages alone.

        Whichever age arrives, the projector's own scan is consulted for the
        task's newest *survival* evidence (P9): a SendMessage resume row can
        sit after the age's anchor, and the arbitration (and the never-started
        grace) must judge against the latest participation, not the dispatch
        receipt a legitimate stop notice post-dates. The closer anchor wins;
        the scan is the injected seam and its read is memoized, so this adds
        one dict lookup per judgement in practice.
        """

        verdicts: dict[str, Any] = {}
        if oracle is None:
            return verdicts
        # "Now" for the launch age comes from the explicit override, else the
        # oracle's own clock — the same time domain its file probe judges
        # mtimes in — and only then the projector's mint clock. Using the mint
        # clock here would freeze the age whenever a caller pins it.
        if now_ms is not None:
            now_seconds = now_ms / 1000.0
        else:
            oracle_clock = getattr(oracle, "clock", None)
            now_seconds = (
                oracle_clock() if callable(oracle_clock) else self._clock()
            )
        scan = self._session_raw_scan(session)
        participation_times = (
            participation_times_ms(scan) if scan is not None else {}
        )
        # R1c: the age ceiling reads the raw transcript alone. `age` above may
        # come from a caller's free-text supplement or from the card's own mint
        # stamp, and for a hard closure a newer anchor from either of those is
        # not a tie to break -- it is the closure deferred for as long as the
        # session keeps being written. Absent a raw anchor the ceiling declines;
        # the server-side age janitor is the floor under that shape.
        ceiling_ages = participation_ages_seconds(
            scan, now_ms=int(now_seconds * 1000)
        )
        for task_id in sorted(task_ids):
            age = ages.get(task_id)
            if age is None and launched_at is not None:
                age = max(now_seconds - launched_at, 0.0)
            participation_time_ms = participation_times.get(task_id)
            if participation_time_ms is not None:
                participation_age = max(
                    now_seconds - participation_time_ms / 1000.0, 0.0
                )
                if age is None or participation_age < age:
                    age = participation_age
            verdict = oracle.evidence(
                task_id=task_id,
                external_session_id=session.external_session_id,
                cwd=session.cwd,
                terminal_events=events.get(task_id, ()),
                receipt_age_seconds=age,
                ceiling_age_seconds=ceiling_ages.get(task_id),
                # Only when the raw transcript was actually readable: the
                # ceiling has its own anchor exactly when it could look.
                ceiling_anchored=scan is not None,
                attached_live=task_id in attached,
                now_ms=now_ms,
            )
            if verdict is not None:
                verdicts[task_id] = verdict
        return verdicts

    def _evidence_agents(
        self,
        content: AgentCallToolContent,
        verdicts: Mapping[str, Any],
    ) -> dict[str, Any]:
        """Per-task entries for the tasks an evidence closure judged.

        The agents map is what the panel reads for per-task state, so a judged
        task must not keep its old ``running``/``async_launched`` entry. Only
        the judged tasks are rewritten; every other entry — a sibling that was
        already terminal, say — rides through untouched (red team F6).
        """

        entries: dict[str, Any] = {}
        for task_id, verdict in verdicts.items():
            existing = content.agents.get(task_id)
            entry = dict(existing) if isinstance(existing, Mapping) else {}
            status = verdict.agent_status or verdict.closure_status
            if status is not None:
                entry["status"] = status
            entries[task_id] = entry
        return entries

    def _apply_evidence_closure(
        self,
        *,
        content: AgentCallToolContent,
        card: ClaudeAgentCallCard,
        agents: Mapping[str, Any],
        closed_by: str,
        end_time_ms: int | None,
    ) -> AgentCallToolContent:
        """Publish the evidence verdict onto the card's content.

        The agents map carries the terminal status per task, an ``endTime``
        rides the metadata (the panel's final-output timestamp), and the
        ``closedByEvidence`` provenance is stamped beside ``stoppedWithoutTask``
        with the same semantics — free JSON the client may surface.
        """

        merged_agents: dict[str, Any] = {
            agent_id: dict(entry) if isinstance(entry, Mapping) else entry
            for agent_id, entry in content.agents.items()
        }
        for agent_id, entry in agents.items():
            if not isinstance(entry, Mapping):
                continue
            existing = merged_agents.get(agent_id)
            merged_agents[agent_id] = (
                {**existing, **entry} if isinstance(existing, Mapping) else dict(entry)
            )
        metadata = {**dict(content.metadata), "closedByEvidence": closed_by}
        if end_time_ms is not None:
            metadata["endTime"] = end_time_ms
        updated = replace(content, agents=merged_agents, metadata=metadata)
        card.overlay.agents = {
            agent_id: (
                dict(entry) if isinstance(entry, Mapping) else entry
            )
            for agent_id, entry in merged_agents.items()
        }
        return updated


_RAW_SCAN_OVERRIDE: ContextVar[tuple[str, RawTranscriptScan | None] | None] = (
    ContextVar("claude_raw_scan_override", default=None)
)


@contextmanager
def override_raw_scan(
    session: ClaudeSession,
    scan: RawTranscriptScan | None,
) -> Iterator[None]:
    """Use one already-awaited scan for every fold in this async scope.

    The live fold helpers are synchronous and are called from async event
    handlers; without this they would each run their own scan on the event
    loop. The caller prefetches once on the scan service and wraps the fold.
    ``None`` is an explicit "scanned, nothing there" value — it suppresses the
    fallback read just like a real scan.
    """

    token = _RAW_SCAN_OVERRIDE.set((session.session_id, scan))
    try:
        yield
    finally:
        _RAW_SCAN_OVERRIDE.reset(token)


def _read_session_raw_scan(session: ClaudeSession) -> RawTranscriptScan | None:
    """The default raw-scan seam: the reader's own memoized scanner.

    Imported inside the call because ``sessions.reader`` imports this module
    at load time — a module-level import here would close the cycle. The
    reader's ``_read_raw_transcript_scan`` is memoized by (path, size,
    mtime_ns, head/middle/tail signature), so repeated folds over one settle
    cost a stat, three small samples and a dict lookup.

    A caller that already awaited a scan wraps its folds in
    :func:`override_raw_scan`; the override wins so the sync fold never
    touches the file on the event loop.
    """

    override = _RAW_SCAN_OVERRIDE.get()
    if override is not None and override[0] == session.session_id:
        return override[1]
    from connector.runtimes.claude.sessions.reader import (
        _read_raw_transcript_scan,
    )

    return _read_raw_transcript_scan(session)


async def _read_session_raw_scan_async(
    session: ClaudeSession,
    *,
    priority: Literal["foreground", "background"] = "foreground",
) -> RawTranscriptScan | None:
    """Async seam for callers that can await a bounded background scan."""

    from connector.runtimes.claude.sessions.reader import (
        _read_raw_transcript_scan_async,
    )

    return await _read_raw_transcript_scan_async(session, priority=priority)


def _terminal_time_order_override(
    *,
    previous_status: str | None,
    previous_time_ms: int | None,
    incoming_status: str | None,
    incoming_time_ms: int | None,
) -> bool:
    """Whether a strictly later engine terminal may replace a terminal card (F4b).

    ``.local-dev/subagent-alias-durability-tasks.md`` rt2, red team CONFIRMED:
    once a card has been closed — by an evidence sweep, a stale notice, or a
    file-staleness judgment — the terminal stickiness of
    ``resolve_agent_card_status`` refused every later engine verdict, so a
    wrongly-closed task could never be corrected by the engine's own honest
    completion. Time order is the correction's outer arbitration: a terminal
    fold replaces a terminal card only when the incoming event is *strictly
    later* than the time the card recorded for its closure. Both times must be
    present; a card closed without an engine time (the stop path's subjective
    ``stoppedWithoutTask`` judgment) has nothing to order against and stays
    sticky, and a same-instant or older engine terminal is exactly the late,
    superseded frame the stop race is defended against.

    ``closure_rank`` stays the *inner* arbiter — it orders simultaneous
    verdicts within one adjudication (a card's several tasks, the same-time
    ``interrupted``-beats-``done`` rule) and is deliberately not consulted
    here; the two layers cannot disagree, because this only moves a card onto a
    strictly newer engine verdict, never re-ranks a tie.
    """

    return (
        previous_status in AGENT_CARD_TERMINAL_STATUSES
        and incoming_status in AGENT_CARD_TERMINAL_STATUSES
        and previous_time_ms is not None
        and incoming_time_ms is not None
        and incoming_time_ms > previous_time_ms
    )


def terminal_publish_superseded(
    incoming: RuntimeTimelineItem,
    published: RuntimeTimelineItem | None,
) -> bool:
    """Whether a terminal item must not be published over a published terminal.

    Red team P10 / N1 (alias-durability rt2 round 2). The sweep computes its
    items synchronously and publishes them across awaits; a fold can land an
    honest terminal on the same id in between, and the sweep's stale item —
    built from the pre-fold snapshot — then lands last, leaving
    ``session.timeline_items`` showing a worse terminal than the in-memory
    card. Nothing re-judges it (a terminal published state masks the card from
    the next sweep's candidates), so the divergence persists; this is the
    publication-side half of F4b, the same outer time order applied where both
    publication loops (the fold's and the sweep's) can share it.

    Drops the incoming item when it is terminal, the currently published state
    of the same id is terminal too, and it is not strictly newer — with the
    verdict itself deciding the strictness: a *rival* verdict (different
    status) must be strictly newer than the published one, while a republish
    of the *same* verdict is enrichment (the CLI's terminal burst closes with
    ``task_updated``'s end time and then ``task_notification``'s verbatim
    summary; findings §8.6) and passes at equal time, dropped only when it
    would walk the recorded time backwards. An undated rival is never provably
    newer and is dropped; a published state with no time is a closure nothing
    can be ordered against, so a timed rival passes rather than being dropped
    — or the stop closure's undated interruption could never be corrected by
    the engine's own dated completion. ``closure_rank`` is untouched: this
    orders times, never ties.
    """

    if published is None:
        return False
    if incoming.status not in AGENT_CARD_TERMINAL_STATUSES:
        return False
    if published.status not in AGENT_CARD_TERMINAL_STATUSES:
        return False
    published_time_ms = _content_end_time_ms(published.content)
    if published_time_ms is None:
        return False
    incoming_time_ms = _content_end_time_ms(incoming.content)
    if incoming.status != published.status:
        if incoming_time_ms is None:
            return True
        return incoming_time_ms <= published_time_ms
    if incoming_time_ms is None:
        return False
    return incoming_time_ms < published_time_ms


def _content_end_time_ms(content: Mapping[str, Any]) -> int | None:
    """The flat ``endTime`` every closure surface writes onto item content."""

    value = content.get("endTime")
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    return None


def _recorded_closure_time_ms(
    card: ClaudeAgentCallCard | None,
    published: RuntimeTimelineItem | None,
) -> int | None:
    """The time a closure recorded, read off the live or published record (F4b).

    The in-memory card keeps it on its overlay (evidence closures and dated
    folds both write it there); a card that survives only as a published
    timeline item — the restart shape — carries the same value flat on its
    content, where every closure surface writes it. ``None`` means no engine
    time was recorded — exactly the stop path's ``stoppedWithoutTask`` shape,
    and the reason it stays sticky.
    """

    if card is not None:
        return card.overlay.end_time
    if published is None:
        return None
    value = published.content.get("endTime")
    if isinstance(value, int) and not isinstance(value, bool):
        return value
    return None


def _fold_task_ids(overlay: ClaudeAgentTaskOverlay) -> tuple[str, ...]:
    """The task ids one fold names, deduplicated in encounter order."""

    seen: dict[str, None] = {}
    for task_id in overlay.agents:
        if isinstance(task_id, str) and task_id:
            seen.setdefault(task_id, None)
    return tuple(seen)


def _is_agent_call_item(item: RuntimeTimelineItem) -> bool:
    """Whether one published timeline item is an Agent-call card.

    The mint guard of the sibling walk (red team F2): ids are shared between
    Agent cards and ordinary tool rows, so "a card already exists here" is only
    true when the published row is an ``agent_call``.
    """

    if item.type != "tool":
        return False
    content = item.content
    return isinstance(content, Mapping) and content.get("kind") == "agent_call"


def _published_evidence_closed_content(
    content: Mapping[str, Any],
    *,
    verdicts: Mapping[str, Any],
    closed_by: str,
    end_time_ms: int | None,
) -> dict[str, Any]:
    """Rewrite a published card's mapping content for an evidence closure (D1).

    Mirrors the card path's ``_apply_evidence_closure`` and the history
    post-pass's ``_evidence_closed_content``: the judged tasks' agents entries
    carry their own closure status so the panel stops showing ``running``,
    while every unjudged sibling rides through untouched (F6).
    ``closedByEvidence``/``endTime`` ride flat beside ``kind`` — the same free
    JSON keys every other closure surface publishes, so one client shape.
    """

    new_content = {**dict(content), "closedByEvidence": closed_by}
    if end_time_ms is not None:
        new_content["endTime"] = end_time_ms
    agents = content.get("agents")
    if isinstance(agents, Mapping):
        merged: dict[str, Any] = {
            agent_id: dict(entry) if isinstance(entry, Mapping) else entry
            for agent_id, entry in agents.items()
        }
        for task_id, verdict in verdicts.items():
            existing = merged.get(task_id)
            entry = dict(existing) if isinstance(existing, Mapping) else {}
            status = verdict.agent_status or verdict.closure_status
            if status is not None:
                entry["status"] = status
            merged[task_id] = entry
        new_content["agents"] = merged
    return new_content


def _evidence_usage(
    session: ClaudeSession,
    task_ids: Iterable[str],
) -> dict[str, int]:
    """The judged tasks' real input/output split from their transcripts.

    The wire's ``total_tokens`` is the last call's context size, not what the
    run consumed (2026-10-21). At closure the subagent transcript is final, so
    the panel gets the numbers people mean by "usage": summed non-cached input
    and summed output over every call of those tasks. Fail-soft — a missing
    file simply leaves the wire value in place.
    """

    totals: dict[str, int] = {}
    for task_id in sorted(set(task_ids)):
        usage = subagent_token_usage(
            cwd=session.cwd,
            external_session_id=session.external_session_id,
            task_id=task_id,
            force=True,
        )
        for key, value in (usage or {}).items():
            totals[key] = totals.get(key, 0) + value
    return totals


def _collect_agent_task_ids(content: Mapping[str, Any], into: set[str]) -> None:
    """Add the task ids an agent-call content names to ``into`` (in place)."""

    agents = content.get("agents")
    if not isinstance(agents, Mapping):
        return
    into.update(
        agent_id
        for agent_id in agents
        if isinstance(agent_id, str) and agent_id
    )


def _fallback_task_ids(agents: Mapping[str, Any]) -> frozenset[str]:
    """Named tasks with no terminal status of their own (N3 fallback).

    A card that is not terminal but has no open entry is judged on these: the
    status-less and unknown-status entries, which nothing else would ever
    settle. An entry that already names a terminal outcome is left alone — it
    is the card's own record of the task's end, and re-judging it from a file
    could only walk a finished task backwards.
    """

    return frozenset(
        agent_id
        for agent_id, entry in agents.items()
        if isinstance(agent_id, str)
        and agent_id
        and agent_task_terminal_status(
            _string(entry.get("status")) if isinstance(entry, Mapping) else None
        )
        is None
    )


def _closure_rank(candidate: tuple[str, str, int | None, str | None]) -> tuple[int, int]:
    return closure_rank(candidate[0])


def synthesized_agent_call_content(
    session: ClaudeSession,
    call: ClaudePendingToolCall,
) -> AgentCallToolContent:
    """Rebuild the dispatch plus recoverable receipt from the full lookup.

    The import sync window is a suffix of the transcript, so a background
    task's notification can arrive in a later pass than the dispatch and its
    launch receipt. The lookup keeps the dispatch's block, turn and matching
    result block; rebuilding both through the same content constructors makes
    an incremental terminal fold stable with a full-window projection.
    """

    block = call.block
    tool_input = block.tool_input if isinstance(block.tool_input, Mapping) else {}
    content = claude_agent_call_content(
        tool_use_id=block.tool_use_id,
        tool_input=tool_input,
        parent_item_id=_parent_tool_item_id(session, block),
    )
    receipt = call.result_block
    if receipt is None:
        return content

    output = _result_text(receipt.tool_result)
    details = dict(receipt.tool_result_metadata or {})

    result_metadata: dict[str, Any] = {
        "toolUseId": receipt.tool_use_id,
        "toolName": block.tool_name,
        "input": block.tool_input,
        "text": output,
        "outputText": output,
        "outputPreview": _preview_text(output),
        "outputLength": len(output),
        "isError": receipt.is_error,
        **({"synthetic": True, "missingResult": True} if receipt.is_synthetic else {}),
        **({"error": output} if receipt.is_error else {}),
    }
    return complete_claude_agent_call_content(
        content,
        output=output,
        result=receipt.tool_result,
        is_error=receipt.is_error,
        result_details=details,
        metadata=result_metadata,
    )


def message_role(message: Any) -> str | None:
    raw_role = _extract(message, "role")
    if isinstance(raw_role, str) and raw_role:
        return raw_role
    nested = _extract(message, "message")
    if isinstance(nested, Mapping):
        raw_nested_role = nested.get("role")
        if isinstance(raw_nested_role, str) and raw_nested_role:
            return raw_nested_role
    raw_type = _extract(message, "type")
    if isinstance(raw_type, str) and raw_type:
        return raw_type
    return {
        "UserMessage": "user",
        "AssistantMessage": "assistant",
        "SystemMessage": "system",
    }.get(message.__class__.__name__)


def message_text(message: Any) -> str | None:
    text = _content_text(_message_content(message))
    if text:
        return text
    result = _extract(message, "result")
    return result if isinstance(result, str) and result else None


# Per-API-call token usage, the shape clients read off an assistant message's
# `content.usage`. The API's usage dicts are snake_case; the published shape is
# camelCase with all four keys always present — a missing count is 0, never
# null (the server's `exclude_none` persistence would drop a null and make a
# replayed history item differ from the live one). `ResultMessage.usage` is
# turn-cumulative and is deliberately never read as a message's usage; only
# per-call values (live frames, stream events, transcript messages) are.
_USAGE_FIELDS: tuple[tuple[str, str], ...] = (
    ("input_tokens", "inputTokens"),
    ("output_tokens", "outputTokens"),
    ("cache_read_input_tokens", "cacheReadTokens"),
    ("cache_creation_input_tokens", "cacheCreationTokens"),
)


def usage_counts(source: Any) -> dict[str, int] | None:
    """Normalize one raw API usage mapping into the wire's four int keys.

    Returns None when there is no usage mapping at all, when it holds none of
    the token counts, or when every counter it holds is zero — an object that
    measured nothing is not a usage, whether it omitted the counts or filled
    them with zeros (publishing four zeros would read as "the context is
    empty" on clients, and an all-zero seed is exactly the shape a
    `message_start` emits before a call has measured anything). A mapping with
    at least one real count still yields all four keys, gaps as 0.
    """

    if not isinstance(source, Mapping):
        return None
    if not any(
        _extract(source, snake, wire) is not None for snake, wire in _USAGE_FIELDS
    ):
        return None
    counts = {wire: _usage_int(source, snake, wire) for snake, wire in _USAGE_FIELDS}
    if not any(counts.values()):
        return None
    return counts


def enrich_usage(
    usage: Mapping[str, int] | None,
    *,
    model: str | None = None,
    probe: ClaudeContextProbe | None = None,
) -> dict[str, Any] | None:
    """The published `content.usage` block for one per-call measurement.

    `usage_counts` stays a pure normalizer; this is the single enrichment step
    every stamping site goes through, adding what measured the call:

    * `model` — the engine's own report wins (it names what actually ran, which
      a gateway makes differ from the catalog's id); the frame's own
      `message.model` is the fallback.
    * `contextWindow` — the engine's reported window, or the id rules
      (`claude_context_window`) while no probe has landed. A model neither
      source can size omits the key; clients then hide their indicator instead
      of guessing.

    Never null: unknown keys are omitted, exactly like the counters' contract.
    """

    if not usage:
        return None
    probed_model = probe.model if probe is not None else None
    resolved_model = probed_model or model
    window = probe.window if probe is not None else None
    if window is None:
        window = claude_context_window(probed_model, model)
    enriched: dict[str, Any] = dict(usage)
    if resolved_model:
        enriched["model"] = resolved_model
    if window is not None:
        enriched["contextWindow"] = int(window)
    return enriched


def message_usage(message: Any) -> dict[str, int] | None:
    """The per-call token usage one assistant frame contributes to its item.

    Live SDK frames carry it top-level (``AssistantMessage.usage``); the
    historical ``SessionMessage`` nests the raw API message, so its usage is
    read from ``message.usage`` there. Subagent sidechain frames
    (``parent_tool_use_id`` set) are not the main conversation and get None —
    the clients only measure the main chain's context. None means "omit the
    key", not "zero".
    """

    parent = _extract(message, "parent_tool_use_id", "parentToolUseId")
    if parent is not None:
        return None
    raw = _extract(message, "usage")
    if not isinstance(raw, Mapping):
        nested = _extract(message, "message")
        raw = _extract(nested, "usage") if isinstance(nested, Mapping) else None
    return usage_counts(raw)


def _usage_int(source: Mapping[str, Any], *names: str) -> int:
    value = _extract(source, *names)
    if isinstance(value, bool):
        return 0
    if isinstance(value, int):
        return value
    if isinstance(value, float):
        return int(value)
    return 0


def is_local_command_chrome(text: str | None) -> bool:
    """Match the CLI's own chrome around a slash command typed into the CLI.

    Four shapes, all replayed as ordinary user messages on the SDK wire (real
    session 84275e9e, 2026-10-02): the caveat wrapper the CLI writes before its
    command echo, the `<command-name>` echo of the command line itself, and the
    `<local-command-stdout>` / `<local-command-stderr>` echoes of output the CLI
    keeps for itself. None is conversation content; projecting any of them
    publishes phantom user bubbles for a command the user typed into the CLI, not
    into the app.
    """

    if not text:
        return False
    return text.strip().startswith(CLAUDE_LOCAL_COMMAND_CHROME_PREFIXES)


def is_compact_summary_text(text: str | None) -> bool:
    """Match Claude's compaction summary by its fixed CLI opening sentence."""

    return bool(text) and text.strip().startswith(CLAUDE_COMPACT_SUMMARY_PREFIX)


def is_task_notification_message(message: Any) -> bool:
    """Whether a message is the CLI's persisted background-task notice.

    Two channels, same as the bubble suppression below: the SDK keeps
    ``origin.kind`` on some paths and strips it on others (the top-level
    transcript read drops it), so the text's own wrapper is the fallback
    that works on every surface. The terminal fold and the "no bubble" skip
    must agree on what counts as a notice, so both read this one answer.
    """

    origin = _extract(message, "origin")
    if _extract(origin, "kind") == "task-notification":
        return True
    return is_task_notification_text(message_text(message))


def is_synthetic_control_message(message: Any) -> bool:
    role = message_role(message)
    text = message_text(message)
    if is_task_notification_message(message):
        return True
    if message.__class__.__name__ == "HookEventMessage":
        # The CLI's own hook lifecycle narration (SessionStart:compact,
        # PreToolUse, …). It rides the same stream as conversation messages but
        # is chrome: no reply is owed for it, and in the ghost incident it
        # arrived right after the command turn had already settled, minting an
        # execution from silence that hung forever.
        return True
    if text is None:
        return False
    normalized = text.strip()
    if role == "user" and normalized in CLAUDE_INTERRUPTED_REQUEST_MARKERS:
        return True
    if role == "user" and is_compact_summary_text(normalized):
        return True
    if role == "user" and is_local_command_chrome(normalized):
        return True
    if role == "assistant" and is_context_report_text(normalized):
        # The connector's own `/context` calibration is a local command whose
        # assistant frame is CLI output, not an answer: if a probe's frames
        # outlive the probe (timeout, transport drop), the reader must buffer
        # them as chrome rather than mint a scheduled turn — and a turn that
        # inherits one must not publish it as a bubble.
        return True
    return (
        role == "assistant"
        and normalized == CLAUDE_NO_RESPONSE_MARKER
        and message_model(message) == "<synthetic>"
    )


def message_model(message: Any) -> str | None:
    nested = _extract(message, "message")
    if isinstance(nested, Mapping):
        value = _extract(nested, "model")
        if isinstance(value, str) and value:
            return value
    value = _extract(message, "model")
    return value if isinstance(value, str) and value else None


def receipt_agent_id(
    result_metadata: Mapping[str, Any] | None,
    output: str | None,
) -> str | None:
    """The background task id an async Agent launch receipt names.

    The SDK's historical ``SessionMessage`` drops the transcript's
    ``toolUseResult``, so the receipt body (``agentId: <id>``) is the only
    identity channel there; metadata covers raw-transcript readers.
    """

    details = result_metadata if isinstance(result_metadata, Mapping) else {}
    for key in ("agentId", "agent_id"):
        value = details.get(key)
        if isinstance(value, str) and value:
            return value
    if not output or "agentId:" not in output:
        return None
    match = re.search(r"(?m)^\s*agentId:\s*([A-Za-z0-9_-]+)", output)
    return match.group(1) if match is not None else None


def message_tool_blocks(message: Any) -> tuple[ClaudeToolBlock, ...]:
    content = _message_content(message)
    if not isinstance(content, list | tuple):
        return ()
    parent_tool_use_id = _string(
        _extract(message, "parent_tool_use_id", "parentToolUseId")
    )
    result_metadata = _mapping(_extract(message, "tool_use_result", "toolUseResult"))
    # The assistant message this frame's tool calls belong to. A `tool_use`
    # block records it so the row can declare its position inside one message
    # regardless of arrival order; a bare `tool_result` frame is a different
    # (user) message and declares neither. The block index is *not* set here:
    # the engine streams one block per frame, so this frame's `content` index
    # is always 0 and useless — the projector assigns the real in-message index
    # when it projects the tool_use (see `ClaudeMessageProjector`).
    native_message_id = message_id(message)
    blocks: list[ClaudeToolBlock] = []
    for block in content:
        block_type = _block_type(block)
        if block_type == "tool_use":
            blocks.append(
                ClaudeToolBlock(
                    block_type="tool_use",
                    tool_use_id=_string(
                        _extract(block, "id", "tool_use_id", "toolUseId")
                    )
                    or _stable_id("tool", repr(block)),
                    tool_name=_string(_extract(block, "name", "tool_name", "toolName"))
                    or "tool",
                    tool_input=_extract(block, "input", "tool_input", "toolInput")
                    or {},
                    parent_tool_use_id=parent_tool_use_id,
                    native_message_id=native_message_id,
                )
            )
        elif block_type == "tool_result":
            result = _extract(block, "content", "result", "toolResult")
            output = _content_text(result)
            metadata = result_metadata
            if is_async_agent_receipt(metadata, output):
                # The SDK's historical reader drops the transcript's
                # toolUseResult, so a launch receipt there keeps only its body.
                # Restore the identity/status the raw transcript carried so
                # every downstream consumer sees one receipt shape.
                merged = dict(metadata or {})
                agent_id = receipt_agent_id(metadata, output)
                if agent_id is not None and not (
                    merged.get("agentId") or merged.get("agent_id")
                ):
                    merged["agentId"] = agent_id
                merged.setdefault("status", "async_launched")
                metadata = merged
            blocks.append(
                ClaudeToolBlock(
                    block_type="tool_result",
                    tool_use_id=_string(_extract(block, "tool_use_id", "toolUseId"))
                    or _stable_id("tool", repr(block)),
                    tool_result=result,
                    is_error=_extract(block, "is_error", "isError") is True,
                    parent_tool_use_id=parent_tool_use_id,
                    tool_result_metadata=metadata,
                )
            )
    return tuple(blocks)


def message_content_block_count(message: Any) -> int:
    """How many content blocks this (possibly single-block) message line holds.

    Production history/SDK lines carry ONE block per message object while
    several lines share the same assistant message id. A projection that
    declares an absolute index must advance a per-message-id counter by this
    count, not restart at the line's own ``enumerate`` (which is always 0).
    """

    content = _message_content(message)
    if not isinstance(content, list | tuple):
        return 0
    return len(content)


def message_tool_use_content_indexes(message: Any) -> dict[str, int]:
    """``tool_use id → absolute content index`` for one full message.

    Only the history/turn-end projection holds the whole ``content`` array
    (a live frame carries one block and reports index 0). A message the
    runtime cannot enumerate returns ``{}`` and its tool rows keep
    ``contentBlockIndex`` unset.
    """

    content = _message_content(message)
    if not isinstance(content, list | tuple):
        return {}
    indexes: dict[str, int] = {}
    for index, block in enumerate(content):
        if _block_type(block) != "tool_use":
            continue
        tool_use_id = _string(_extract(block, "id", "tool_use_id", "toolUseId"))
        if tool_use_id:
            indexes.setdefault(tool_use_id, index)
    return indexes


def message_text_content_index(message: Any) -> int | None:
    """The index of the message's first text block, or ``None``.

    The body row is one merged markdown row for the whole message; the first
    text block's index is where that row belongs in the real block order.
    """

    content = _message_content(message)
    if not isinstance(content, list | tuple):
        return None
    for index, block in enumerate(content):
        # Same predicate as `_content_text`: an SDK/dict block is a body block
        # when it carries a non-empty ``text``. `_block_type` cannot answer this
        # (the SDK classes spell their kind in the class name, and only the
        # tool kinds are mapped).
        text = _extract(block, "text")
        if isinstance(text, str) and text:
            return index
    return None


def message_system_blocks(message: Any) -> tuple[ClaudeSystemBlock, ...]:
    content = _message_content(message)
    if not isinstance(content, list | tuple):
        return ()
    blocks: list[ClaudeSystemBlock] = []
    for index, block in enumerate(content):
        block_type = _block_type(block)
        if block_type not in {
            "thinking",
            "reasoning",
            "redacted_thinking",
            "system",
            "error",
        }:
            continue
        blocks.append(
            ClaudeSystemBlock(
                block_type=block_type,
                block_index=index,
                text=_system_block_text(block),
                metadata=_system_block_metadata(block),
            )
        )
    return tuple(blocks)


def message_session_id(message: Any) -> str | None:
    value = _extract(message, "session_id", "sessionId")
    if isinstance(value, str) and value:
        return value
    data = _extract(message, "data")
    if not isinstance(data, Mapping):
        return None
    nested = _extract(data, "session_id", "sessionId")
    return nested if isinstance(nested, str) and nested else None


def message_id(message: Any) -> str | None:
    nested = _extract(message, "message")
    if isinstance(nested, Mapping):
        value = _extract(nested, "id")
        if isinstance(value, str) and value:
            return value
    value = _extract(message, "message_id", "messageId", "id", "uuid")
    if isinstance(value, str) and value:
        return value
    # `SystemMessage` carries only `subtype` plus the untouched payload, so a
    # compaction boundary's uuid lives in `.data` and nowhere else.
    data = _extract(message, "data")
    if not isinstance(data, Mapping):
        return None
    nested = _extract(data, "message_id", "messageId", "id", "uuid")
    return nested if isinstance(nested, str) and nested else None


def is_result_message(message: Any) -> bool:
    if message.__class__.__name__ == "ResultMessage":
        return True
    raw_type = _extract(message, "type")
    subtype = _extract(message, "subtype")
    return raw_type == "result" or (isinstance(subtype, str) and "result" in subtype)


def message_is_error(message: Any) -> bool:
    return _extract(message, "is_error", "isError") is True


def message_error_text(message: Any) -> str | None:
    errors = _extract(message, "errors")
    if isinstance(errors, list) and errors:
        return "; ".join(str(error) for error in errors)
    value = _extract(message, "error", "terminal_reason", "terminalReason")
    return value if isinstance(value, str) and value else None


def _content_text(content: Any) -> str | None:
    if isinstance(content, str):
        return content
    if not isinstance(content, list | tuple):
        return None
    parts: list[str] = []
    for block in content:
        text = _extract(block, "text")
        if isinstance(text, str) and text:
            parts.append(text)
    return "\n".join(parts) if parts else None


def _message_content(message: Any) -> Any:
    nested = _extract(message, "message")
    if isinstance(nested, Mapping):
        return nested.get("content")
    return _extract(message, "content")


def _block_type(block: Any) -> str | None:
    raw_type = _extract(block, "type")
    if isinstance(raw_type, str) and raw_type:
        return raw_type
    name = block.__class__.__name__.lower()
    if "tooluse" in name or "tool_use" in name:
        return "tool_use"
    if "toolresult" in name or "tool_result" in name:
        return "tool_result"
    if "thinking" in name or "reasoning" in name:
        return "thinking"
    if "error" in name:
        return "error"
    if "system" in name:
        return "system"
    return None


def _reasoning_block_is_displayable(block: ClaudeSystemBlock) -> bool:
    """Whether a reasoning block would render with visible text.

    Mirrors the client's caliber (`TimelineText.reasoning` in
    `TimelineEntryPresentation.swift`): the `summaries` win when the list has
    any non-empty text, otherwise the first non-empty of rawText/text/summary;
    the winner is trimmed, and an empty result draws only the bare marker.
    Read here too so the connector never publishes a row the client would
    have nothing to show for.
    """

    return bool(_reasoning_display_text(block).strip())


def _reasoning_display_text(block: ClaudeSystemBlock) -> str:
    metadata = block.metadata or {}
    summaries = _summary_texts(metadata.get("summaries"))
    if summaries:
        return "\n\n".join(summaries)
    raw_text = metadata.get("rawText")
    if isinstance(raw_text, str) and raw_text:
        return raw_text
    if block.text:
        return block.text
    summary = metadata.get("summary")
    return summary if isinstance(summary, str) else ""


def _summary_texts(value: Any) -> list[str]:
    """The client's summary entries: `{"text": ...}` mappings with real text."""

    if not isinstance(value, list | tuple):
        return []
    texts: list[str] = []
    for entry in value:
        text = entry.get("text") if isinstance(entry, Mapping) else None
        if isinstance(text, str) and text:
            texts.append(text)
    return texts


def _system_content(
    block: ClaudeSystemBlock,
    usage: Mapping[str, Any] | None = None,
) -> Any:
    metadata = {
        "blockType": block.block_type,
        **dict(block.metadata or {}),
        **({"usage": dict(usage)} if usage else {}),
    }
    if block.block_type in REASONING_BLOCK_TYPES:
        return ReasoningSystemContent(
            text=block.text,
            metadata=metadata,
        )
    if block.block_type == "system":
        return GenericSystemContent(
            text=block.text,
            metadata=metadata,
        )
    if block.block_type == "error":
        return ErrorSystemContent(
            text=block.text,
            metadata=metadata,
        )
    return UnknownSystemContent(
        text=block.text,
        metadata=metadata,
    )


def _system_block_text(block: Any) -> str | None:
    value = _extract(block, "thinking", "text", "content", "message")
    if isinstance(value, str) and value:
        return value
    if isinstance(value, list | tuple):
        return _content_text(value)
    return None


def _system_block_metadata(block: Any) -> Mapping[str, Any]:
    if not isinstance(block, Mapping):
        return {}
    return {
        key: value
        for key, value in block.items()
        if key not in {"type", "thinking", "text", "content", "message"}
    }


def _tool_call_content(
    block: ClaudeToolBlock,
    parent_item_id: str | None = None,
) -> ToolTimelineContent:
    tool_name = block.tool_name or "tool"
    tool_input = block.tool_input if isinstance(block.tool_input, Mapping) else {}
    common = {
        "toolUseId": block.tool_use_id,
        "toolName": tool_name,
        "input": block.tool_input,
        # The call's per-call usage, when the frame carried one. It rides the
        # metadata `complete_tool_content` merges forward, so the completed
        # row keeps it too. The Agent card is deliberately excluded: its
        # `usage` field already carries the subagent's own totals.
        **({"usage": dict(block.usage)} if block.usage else {}),
        # L2: a frame parented to a tool call belongs to that call's card.
        # AgentCallToolContent already publishes this convention for nested
        # Agent calls; ordinary tool rows minted from subagent frames now carry
        # it too so clients can fold them into the Agent card. Main-agent rows
        # (no parent) are untouched.
        **({"parentItemId": parent_item_id} if parent_item_id is not None else {}),
    }
    if tool_name == "Bash":
        command = _string(tool_input.get("command") or tool_input.get("cmd")) or ""
        return CommandToolContent(
            command=command,
            input=dict(tool_input),
            metadata={
                **common,
                "description": _string(tool_input.get("description")) or command,
                "cwd": _string(tool_input.get("cwd")),
                **(
                    {"runInBackground": tool_input.get("run_in_background")}
                    if isinstance(tool_input.get("run_in_background"), bool)
                    else {}
                ),
            },
        )
    if tool_name in CLAUDE_FILE_CHANGE_TOOLS:
        return FileChangeToolContent(
            input=dict(tool_input),
            metadata={
                **common,
                "changes": _file_changes(tool_name, tool_input),
                **(
                    {"lineStat": payload}
                    if (payload := line_stat_payload(
                        claude_call_stat(tool_name, tool_input)
                    ))
                    is not None
                    else {}
                ),
            },
        )
    if tool_name in {"WebFetch", "WebSearch"}:
        return WebSearchToolContent(
            title=tool_name,
            input=dict(tool_input),
            metadata={
                **common,
                "query": _string(tool_input.get("query")),
                "url": _string(tool_input.get("url")),
                "action": dict(tool_input),
            },
        )
    if tool_name == "AskUserQuestion":
        return InputRequestToolContent(
            title=tool_name,
            input=dict(tool_input),
            metadata={
                **common,
                "questions": tool_input.get("questions", []),
            },
        )
    if tool_name == "Agent":
        return claude_agent_call_content(
            tool_use_id=block.tool_use_id,
            tool_input=tool_input,
            parent_item_id=parent_item_id,
        )
    mcp_parts = _mcp_parts(tool_name)
    if mcp_parts is not None:
        server, tool = mcp_parts
        return McpToolContent(
            title=tool,
            input=dict(tool_input),
            metadata={
                **common,
                "server": server,
                "tool": tool,
                "arguments": dict(tool_input),
            },
        )
    return ToolCallContent(
        title=tool_name,
        input=block.tool_input,
        metadata={
            **common,
            "name": tool_name,
            "tool": tool_name,
            "arguments": tool_input
            if isinstance(tool_input, Mapping)
            else block.tool_input,
        },
    )


def _read_file_metadata(details: Mapping[str, Any]) -> dict[str, Any] | None:
    """The official ReadFileMetadata the CLI attaches to a Read result.

    The transcript row carries ``toolUseResult.file`` with ``numLines`` /
    ``startLine`` / ``totalLines`` / ``truncatedByTokenCap`` (verified on a
    3000-line Read: 1769 / 1 / 3000 / true). The official app uses these to
    show the "truncated at the tool output limit" footnote; AA previously
    dropped them when it built the tool row.
    """

    file = details.get("file")
    if not isinstance(file, Mapping):
        return None
    metadata: dict[str, Any] = {}
    path = file.get("filePath")
    if isinstance(path, str) and path:
        metadata["filePath"] = path
    for key in ("numLines", "startLine", "totalLines"):
        value = file.get(key)
        if isinstance(value, int) and not isinstance(value, bool):
            metadata[key] = value
    if isinstance(file.get("truncatedByTokenCap"), bool):
        metadata["truncatedByTokenCap"] = file["truncatedByTokenCap"]
    return metadata or None


def _tool_result_is_truncated(
    details: Mapping[str, Any],
    read_metadata: Mapping[str, Any] | None,
) -> bool:
    """Whether the tool itself reports this result as cut.

    Only the tool's own truncation signal counts. A Read that returned a
    requested ``offset``/``limit`` slice is not truncated — ``numLines <
    totalLines`` merely says the caller asked for a range, and marking it
    would put the official "truncated at the tool output limit" footnote on
    an intentional partial read (2026-11-02). The token cap and the generic
    flags are the only authorities. A deferred *client* window is not this
    either: it says the row was not loaded, not that the output was cut.
    """

    for key in ("truncated", "isTruncated", "truncatedByTokenCap"):
        if details.get(key) is True:
            return True
    if read_metadata is not None:
        if read_metadata.get("truncatedByTokenCap") is True:
            return True
    return False


def _tool_result_content(
    block: ClaudeToolBlock,
    call: ClaudeToolBlock | None,
    parent_item_id: str | None = None,
) -> ToolTimelineContent:
    output = _result_text(block.tool_result)
    details = (
        block.tool_result_metadata
        if isinstance(block.tool_result_metadata, Mapping)
        else {}
    )
    read_metadata = _read_file_metadata(details)
    result_metadata: dict[str, Any] = {
        "toolUseId": block.tool_use_id,
        "toolName": call.tool_name if call else None,
        "input": call.tool_input if call else None,
        "text": output,
        "outputText": output,
        "outputPreview": _preview_text(output),
        "outputLength": len(output),
        "isError": block.is_error,
        **({"readMetadata": read_metadata} if read_metadata is not None else {}),
        **({"truncated": True} if _tool_result_is_truncated(details, read_metadata) else {}),
        **({"synthetic": True, "missingResult": True} if block.is_synthetic else {}),
        **({"error": output} if block.is_error else {}),
    }
    if call is not None and call.tool_name == "AskUserQuestion":
        # The answered card replays from this row after the notice is gone
        # (the connector drops terminal notices), so the completed content
        # keeps the transcript's structured questions/answers. The generic
        # metadata above only carries text/preview fields; `details` is the
        # transcript's `toolUseResult` ({questions, answers}).
        for key in ("questions", "answers"):
            value = details.get(key)
            if value is not None:
                result_metadata[key] = value
    if call is not None and call.tool_name in CLAUDE_FILE_CHANGE_TOOLS:
        # The call-time count is provisional (an Edit may run with
        # replace_all, a Write may overwrite). The result's structuredPatch /
        # fileWriteKind is authoritative; `complete_tool_content` merges this
        # payload over the call's, so the settled row carries the final value.
        call_input = call.tool_input if isinstance(call.tool_input, Mapping) else {}
        if block.is_synthetic:
            # The result row was reconstructed because the transcript lost it:
            # the call may or may not have landed. Never publish the call-time
            # estimate as an exact settled count.
            stat_payload = {"uncounted": True}
        else:
            stat_payload = line_stat_payload(
                claude_result_stat(
                    call.tool_name,
                    call_input,
                    details,
                    output,
                    is_error=block.is_error,
                )
            )
        if stat_payload is not None:
            result_metadata["lineStat"] = stat_payload
    call_content = (
        _tool_call_content(call, parent_item_id=parent_item_id)
        if call is not None
        else None
    )
    if call_content is not None:
        if isinstance(call_content, AgentCallToolContent):
            details = dict(block.tool_result_metadata or {})
            return complete_claude_agent_call_content(
                call_content,
                output=output,
                result=block.tool_result,
                is_error=block.is_error,
                result_details=details,
                metadata=result_metadata,
            )
        return complete_tool_content(
            call_content,
            output=output,
            result=block.tool_result,
            is_error=block.is_error,
            exit_code=_tool_result_exit_code(block.tool_result),
            metadata=result_metadata,
        )
    return ToolResultContent(
        output=output,
        exit_code=_tool_result_exit_code(block.tool_result),
        metadata={
            **result_metadata,
            "result": block.tool_result,
            "orphan": True,
            # Same L2 convention as the call rows: a subagent's orphaned result
            # still names the card it belongs to.
            **({"parentItemId": parent_item_id} if parent_item_id is not None else {}),
        },
    )


def _tool_result_exit_code(result: Any) -> int | None:
    if not isinstance(result, Mapping):
        return None
    value = result.get("exit_code", result.get("exitCode"))
    return value if isinstance(value, int) and not isinstance(value, bool) else None


def _parent_tool_item_id(
    session: ClaudeSession,
    block: ClaudeToolBlock | None,
) -> str | None:
    if block is None or block.parent_tool_use_id is None:
        return None
    return stable_tool_item_id(session, block.parent_tool_use_id)


def _file_changes(
    tool_name: str,
    tool_input: Mapping[str, Any],
) -> tuple[Mapping[str, Any], ...]:
    path = _string(
        tool_input.get("file_path")
        or tool_input.get("notebook_path")
        or tool_input.get("path")
    )
    action = "add" if tool_name == "Write" else "update"
    diff = _file_diff(tool_name, path or "", tool_input)
    return (
        {
            "path": path,
            "action": action,
            "kind": {"type": action},
            "toolName": tool_name,
            **({"diff": diff} if diff else {}),
        },
    )


def _file_diff(
    tool_name: str,
    path: str,
    tool_input: Mapping[str, Any],
) -> str | None:
    if tool_name == "Write":
        return _string(tool_input.get("content"))
    if tool_name == "Edit":
        return _edit_diff(
            path,
            _string(tool_input.get("old_string")) or "",
            _string(tool_input.get("new_string")) or "",
        )
    if tool_name == "MultiEdit":
        edits = tool_input.get("edits")
        if not isinstance(edits, list):
            return None
        parts: list[str] = []
        for edit in edits:
            if not isinstance(edit, Mapping):
                continue
            parts.append(
                _edit_diff(
                    path,
                    _string(edit.get("old_string")) or "",
                    _string(edit.get("new_string")) or "",
                    include_header=not parts,
                )
            )
        return "\n".join(part for part in parts if part) or None
    if tool_name == "NotebookEdit":
        return _edit_diff(path, "", _result_text(tool_input.get("new_source")))
    return None


def _edit_diff(
    path: str,
    old: str,
    new: str,
    *,
    include_header: bool = True,
) -> str:
    lines: list[str] = []
    if include_header:
        lines.extend([f"--- {path}", f"+++ {path}"])
    lines.append("@@")
    if old:
        lines.extend(f"-{line}" for line in old.splitlines())
    if new:
        lines.extend(f"+{line}" for line in new.splitlines())
    return "\n".join(lines)


def _result_text(result: Any) -> str:
    if isinstance(result, str):
        return result
    text = _content_text(result)
    if text:
        return text
    if result is None:
        return ""
    return json.dumps(result, ensure_ascii=False, sort_keys=True, default=str)


def _preview_text(value: str, limit: int = 4000) -> str:
    return value[-limit:]


def _string(value: Any) -> str | None:
    return value if isinstance(value, str) and value else None


def _mapping(value: Any) -> Mapping[str, Any] | None:
    return value if isinstance(value, Mapping) else None


def _mcp_parts(tool_name: str | None) -> tuple[str, str] | None:
    if not tool_name or not tool_name.startswith("mcp__"):
        return None
    parts = tool_name.split("__", 2)
    if len(parts) != 3 or not parts[1] or not parts[2]:
        return None
    return parts[1], parts[2]


def is_task_event_tool_name(tool_name: str | None) -> bool:
    return bool(
        tool_name
        and tool_name != "Task"
        and tool_name.startswith("Task")
        and len(tool_name) > 4
        and tool_name[4].isupper()
    )


def is_hidden_tool_name(tool_name: str | None) -> bool:
    """Bookkeeping tools that must never surface as timeline tool cards.

    Task-lifecycle plumbing (Cron*/Task*) and the agent session-title tool
    are connector/CLI bookkeeping, not user-visible work. Filtering by name
    at extraction time also drops the matching tool_result (via the id set),
    in both the live projector and the history rebuild, which shares this
    method.
    """

    return is_task_event_tool_name(tool_name) or is_title_tool_name(tool_name)


def _extract(value: Any, *names: str) -> Any:
    if isinstance(value, Mapping):
        for name in names:
            if name in value:
                return value[name]
        return None
    for name in names:
        candidate = getattr(value, name, None)
        if candidate is not None:
            return candidate
    return None


def _stable_id(*parts: Any) -> str:
    return "claude_" + _short(*parts)


def stable_message_item_id(
    session: ClaudeSession,
    native_message_id: str,
) -> str:
    scope = session.external_session_id or session.session_id
    return "claude_msg_" + _short("message", scope, native_message_id)


def stable_turn_result_item_id(session: ClaudeSession, turn_id: str) -> str:
    """The item id of a turn's result-envelope reply (2026-11-10).

    The fallback reply never arrived as a streamed assistant message, so it
    has no native message id of its own. Borrowing the last streamed
    message's id — usually the message that carried the tool calls — put the
    body into that message's group, and the Server's intra-message repair
    then ordered the group ``reasoning → body → tool``: the reply was drawn
    before the calls it followed. The turn is the only identity this text
    really has; the history sync re-keys its rebuilt row to this same id
    (``ClaudeHistorySyncer.bind_turn_result_text``), so the two writers
    converge on one row instead of two.
    """

    scope = session.external_session_id or session.session_id
    return "claude_msg_" + _short("message", scope, f"turn-result:{turn_id}")


def stable_tool_item_id(session: ClaudeSession, tool_use_id: str) -> str:
    scope = session.external_session_id or session.session_id
    return "claude_tool_" + _short("tool", scope, tool_use_id)


def stable_system_item_id(
    *,
    session: ClaudeSession,
    turn_id: str,
    native_message_id: str | None,
    block: ClaudeSystemBlock,
) -> str:
    scope = session.external_session_id or session.session_id
    native_scope = native_message_id or turn_id
    return "claude_system_" + _short(
        "system",
        scope,
        native_scope,
        block.block_index,
        block.block_type,
    )


def _short(*parts: Any) -> str:
    payload = json.dumps(
        parts,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )
    return hashlib.sha256(payload.encode("utf-8")).hexdigest()[:24]
