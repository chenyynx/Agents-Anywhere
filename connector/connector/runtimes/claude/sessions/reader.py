from __future__ import annotations

import hashlib
import json
import re
import time
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass, replace
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, Self

import asyncer

from connector.logging import logger
from connector.runtime_protocol import (
    AgentCallToolContent,
    RuntimeConfig,
    RuntimeTimelineItem,
    RuntimeTimelineSnapshot,
    SessionMeta,
    SessionState,
    is_main_timeline_item,
    mark_turn_interrupted,
    timeline_content_hash,
)
from connector.runtime_protocol.host import RuntimeHostClient
from connector.runtimes.claude.domain.pending_messages import (
    ClaudeClientMessageBinding,
    ClaudeHistoryUserMessage,
    ClaudePendingClientMessageRegistry,
    attachment_echo_base_text,
)
from connector.runtimes.claude.domain.session import (
    ClaudeSession,
    stable_session_id,
)
from connector.runtimes.claude.history.cursor import (
    HISTORY_PROJECTION_VERSION,
    cursor_from_state,
)
from connector.runtimes.claude.history.state import history_cursor_key
from connector.runtimes.claude.sdk.client import SdkLoader, load_sdk
from connector.runtimes.claude.sdk.connection import (
    LEGACY_RECONCILE_PROMPT,
    RECONCILE_DONE_MARKER,
    RECONCILE_PROMPT,
)
from connector.runtimes.claude.sdk.history import (
    list_sdk_sessions,
    read_sdk_session_info,
    read_sdk_session_messages,
)
from connector.runtimes.claude.sdk.tasks import (
    ClaudeTaskEvent,
    task_events_from_notification_text,
)
from connector.runtimes.claude.sessions.bindings import (
    ClaudeSessionBindingStore,
)
from connector.runtimes.claude.sessions.cache import ClaudeSessionStore
from connector.runtimes.claude.sessions.scan_service import (
    Priority,
    get_scan_service,
)
from connector.runtimes.claude.sessions.subagent_oracle import (
    ClaudeSubagentOracle,
    RawTranscriptScan,
    claude_project_key,
    claude_projects_dir,
    participation_times_ms,
    raw_only_notices,
    scan_raw_transcript,
    scan_transcript_file,
    subagent_token_usage,
    verified_dispatch_tasks,
)
from connector.runtimes.claude.sessions.sync_state import ClaudeSessionSyncStateStore
from connector.runtimes.claude.timeline.child_turn import adopt_parent_turns
from connector.runtimes.claude.timeline.agent_calls import (
    AGENT_CARD_TERMINAL_STATUSES,
    DISPATCH_TOOL_NAME,
    ClaudeAgentCallCard,
    ClaudeAgentTaskOverlay,
    agent_task_overlay_for_event,
    agent_task_terminal_status,
    closure_rank,
    open_agent_task_ids,
    resolve_agent_card_status,
)
from connector.runtimes.claude.timeline.messages import (
    ClaudeMessageProjector,
    ClaudePendingToolCall,
    ClaudeToolBlock,
    enrich_usage,
    is_compact_summary_text,
    is_hidden_tool_name,
    is_interrupted_request_message,
    is_synthetic_control_message,
    is_task_notification_message,
    REASONING_BLOCK_TYPES,
    message_id,
    message_model,
    message_role,
    message_system_blocks,
    message_text,
    message_tool_blocks,
    message_usage,
    override_raw_scan,
    receipt_agent_id,
    synthesized_agent_call_content,
)
from connector.runtimes.claude.timeline.block_order import (
    MessageBlockOrder,
    blob_ledgers,
    resolve_message_orders,
    thinking_key,
)

UNRESOLVED_LIVE_HISTORY_IMPORT_TTL_SECONDS = 120.0


class SessionListPage(tuple):
    """A `list_sessions` result that also says what it really read.

    A plain tuple subclass, so every consumer that already iterates, indexes,
    counts or unpacks these results is untouched — what changes is that an
    empty result can finally be *interpreted*. The library rotation sweep
    (task sheet §3 T1) walks the library one window per cycle and used to
    read "empty window" as "end of the library", which is two different
    things wearing the same value (R1 P1-2):

    * a window the SDK never returned, because the read raised — reported
      here as `read_failed`, so the ladder can skip and retry it later
      instead of ending the sweep on it;
    * a window whose sessions were all dropped by the live/active filters —
      reported here as `history_scanned` larger than the page length, so the
      ladder knows the library continues past it.

    `history_scanned` also carries the page-one seam: how many history
    sessions the first page actually exposed. Page 1 is merged with the
    local overlay and then truncated, so local-only sessions push the tail of
    `history[0:limit]` out of the page entirely; those displaced sessions are
    in no window either, which is a coverage hole the ladder starts after the
    seam instead of at a fixed page boundary.

    `page_one_complete` is the first page's own verdict that it covers the
    ENTIRE library (task sheet §3 T1b): the history list read whole (fewer
    rows than the page size, so the SDK hit the end of the list rather than a
    page boundary) with every session it named represented on the merged
    page. A library that small can never prove its end from a window — every
    window past the seam is legitimately empty and an empty window is not
    proof (R1 P1-2/P1-3) — so without this verdict the sweep would read one
    empty window per cycle forever. Only the first page can report it; a
    paged window always leaves it False.
    """

    # No `__slots__`: a variable-length builtin like tuple refuses them, and a
    # per-page dict costs nothing at one page per cycle.
    def __new__(
        cls,
        sessions: tuple[SessionMeta, ...] = (),
        *,
        history_scanned: int | None = None,
        read_failed: bool = False,
        page_one_complete: bool = False,
    ) -> Self:
        page = super().__new__(cls, sessions)
        page.history_scanned = (
            len(page) if history_scanned is None else history_scanned
        )
        page.read_failed = read_failed
        page.page_one_complete = page_one_complete
        return page

    def rescanned(self, sessions: tuple[SessionMeta, ...]) -> SessionListPage:
        """The same read's sessions after filtering/truncation, flags intact.

        This is also the protocol the re-pager in `runtime_protocol` looks for
        by name (R1c): a page type MAY expose a callable ``rescanned`` to say
        "here are my flags on a re-wrapped page", and one that does not is left
        as the plain tuple it always was. It is a protocol, not a method every
        runtime has to implement — `runtime_protocol` cannot import a runtime's
        reader, so the name is the whole contract."""

        return SessionListPage(
            sessions,
            history_scanned=self.history_scanned,
            read_failed=self.read_failed,
            page_one_complete=self.page_one_complete,
        )


def _with_window_order(
    snapshot: RuntimeTimelineSnapshot,
) -> RuntimeTimelineSnapshot:
    """Mark a snapshot's row order as authoritative for the rows it names.

    Used by every snapshot that publishes the local live store (or the visible
    history chain) outside the incremental syncer. Without the flag the Server
    can only append a row it has not seen, so a missed old row lands after the
    newest one (2026-11-10).
    """

    return replace(
        snapshot,
        metadata={**snapshot.metadata, "windowOrder": True},
    )


@dataclass(slots=True)
class ClaudeSessionReader:
    config: RuntimeConfig
    host: RuntimeHostClient
    session_store: ClaudeSessionStore
    sdk_loader: SdkLoader | None
    sync_states: ClaudeSessionSyncStateStore
    pending_messages: ClaudePendingClientMessageRegistry
    bindings: ClaudeSessionBindingStore | None = None
    oracle: ClaudeSubagentOracle | None = None
    #: Tasks the live transport vouches for, per session (F2). A session whose
    #: process the connector is actively driving must not have its cards closed
    #: by file staleness during a history rebuild — a long tool call writes
    #: nothing for a while. Wired to the runner at runtime assembly; None (e.g.
    #: in tests) means "nothing is live", so the staleness logic runs as before.
    live_task_ids: Callable[[ClaudeSession], frozenset[str]] | None = None

    async def list_sessions(
        self,
        limit: int = 100,
        cursor: str | None = None,
        force: bool = False,
    ) -> SessionListPage:
        # Kept separate from the filtered list below: the page's flags
        # describe the READ, and the filters must not erase them.
        history_page = await self._list_history_sessions(
            limit=limit,
            cursor=cursor,
            force=force,
        )
        history_sessions = _filter_history_sessions_for_unresolved_live_sessions(
            runtime_sessions=self.session_store.sessions(),
            local_sessions=self.session_store.list_sessions(limit=limit),
            history_sessions=history_page,
        )
        history_sessions = _filter_history_sessions_for_active_local_sessions(
            runtime_sessions=self.session_store.sessions(),
            history_sessions=history_sessions,
        )
        if cursor is not None:
            # A paged window — any explicit cursor, including 0, where the
            # ladder starts when page 1 displaced its whole exposed range
            # (T1b) — is the library-coverage window (the rotating scan that
            # reaches sessions beyond the first page). The local overlay is
            # liveness freshness and belongs to page 1, which is fetched
            # unchanged every cycle: merging it into a paged window would pull
            # page-1 sessions up and then `[:limit]` would cut the tail of the
            # window — dropping exactly the sessions a coverage sweep exists to
            # reach. A paged window is therefore the raw history window, still
            # guarded by the live/active filters above so an actively driven
            # session is never rebuilt behind the live writer.
            return history_page.rescanned(history_sessions[:limit])
        local_sessions = self.session_store.list_sessions(limit=limit)
        merged = _merge_session_metas(local_sessions, history_sessions)[:limit]
        # Page 1's seam: the merged prefix is sorted by ordering time, so the
        # history sessions that survived truncation are exactly a prefix of the
        # history list. Count them so the rotation ladder can start past them.
        return SessionListPage(
            merged,
            history_scanned=_history_seam_for_page_one(
                merged,
                local_sessions=local_sessions,
            ),
            # A failed history read must reach the page-1 result too: the
            # merged page then holds local-only sessions (or nothing), and
            # without this flag a seam of 0 would be indistinguishable from
            # "the whole exposed history was displaced" (T1b) — which starts
            # the ladder at a position the failed read never proved.
            read_failed=history_page.read_failed,
            page_one_complete=_page_one_covers_library(
                merged_page=merged,
                history_page=history_page,
                history_sessions=history_sessions,
                limit=limit,
            ),
        )

    async def get_session_state(
        self,
        session_id: str,
        external_session_id: str | None = None,
    ) -> SessionState | None:
        local_session = self.session_store.get(session_id, external_session_id)
        if local_session is not None:
            # The caller (Server) owns the canonical session id for every
            # session it created; the Connector's local store keys sessions by
            # an id it may have *derived* from the conversation uuid. After a
            # restart those two ids diverge for platform-created sessions
            # (locally re-derived ``sess_claude_...`` vs Server ``sess_...``),
            # and returning the local id here made the Server reject the state
            # as a mismatched binding (2026-10-12 ``sess_92gAb`` 502).
            #
            # The lookup above reached this session through the caller's
            # ``external_session_id`` when the local id did not match, so the
            # caller's ``session_id`` is the identity to echo back. A caller
            # that gave no id (empty) still gets the local id.
            return SessionState(
                session_id=session_id or local_session.session_id,
                external_session_id=(
                    local_session.external_session_id
                    if local_session.external_session_id is not None
                    else external_session_id
                ),
                runtime="claude",
                status="idle",
                selections=local_session.selections,
                metadata={"source": "claude.session.local.state"},
            )
        if external_session_id is None:
            return None
        if self.bindings is not None:
            # A durable binding resolves the external uuid straight to the
            # Server's id even before any interaction has re-established the
            # in-memory map — the cold-restart path that started the 502.
            binding = await self.bindings.read(external_session_id)
            if binding is not None:
                # Same "caller-supplied id wins" rule as the local branch: a
                # stale binding (its write failed on a fail-soft path, or the
                # Server moved the session) must not shadow the id the Server
                # just supplied, or the binding check rejects the read again.
                return SessionState(
                    session_id=session_id or binding.session_id,
                    external_session_id=external_session_id,
                    runtime="claude",
                    status="idle",
                    selections={},
                    metadata={"source": "claude.session.binding.state"},
                )
        info = await self._read_history_session_info(external_session_id)
        if info is None:
            return None
        return SessionState(
            session_id=session_id,
            external_session_id=external_session_id,
            runtime="claude",
            status="idle",
            selections={},
            metadata={"source": "claude.session.history.state"},
        )

    async def get_session_snapshot(
        self,
        session_id: str,
        external_session_id: str | None = None,
        limit: int | None = None,
    ) -> RuntimeTimelineSnapshot:
        local_session = self.session_store.get(session_id, external_session_id)
        local_snapshot = _with_window_order(
            self.session_store.snapshot(
                session_id=session_id,
                external_session_id=external_session_id,
                limit=limit,
            )
        )
        if external_session_id is None:
            return local_snapshot

        history_snapshot = await self._history_snapshot(
            session_id=session_id,
            external_session_id=external_session_id,
            limit=limit,
        )
        if history_snapshot.items or local_session is None or not local_snapshot.items:
            return history_snapshot
        if local_snapshot.items:
            return local_snapshot
        return history_snapshot

    async def _list_history_sessions(
        self,
        limit: int,
        cursor: str | None,
        force: bool,
    ) -> SessionListPage:
        try:
            sdk = load_sdk(self.sdk_loader)
            sdk_sessions = await list_sdk_sessions(
                sdk,
                limit=limit,
                offset=_cursor_offset(cursor),
            )
        except Exception:  # noqa: BLE001
            # The read did not happen. Say so (R1 P1-2): returning a bare `()`
            # here is indistinguishable from an empty library, and a caller
            # that walks windows would read a failed read as "past the end".
            logger.exception("Claude history session list failed")
            return SessionListPage((), history_scanned=0, read_failed=True)

        metas: list[SessionMeta] = []
        for sdk_session in sdk_sessions:
            external_session_id = _string_attr(sdk_session, "session_id", "sessionId")
            if external_session_id is None:
                continue
            metas.append(
                await self._session_meta_from_sdk_session(
                    sdk_session,
                    external_session_id=external_session_id,
                    force=force,
                )
            )
        # `history_scanned` is the count BEFORE the live/active filters below,
        # which is what makes "this window was emptied by filtering" visible —
        # and before the id-extraction skip above, which is what makes "the SDK
        # filled this window but not one row carried an id we can key on"
        # visible. Counting `metas` here reported the *survivors* of both
        # filters, so a window the SDK really filled could reach the ladder as
        # `history_scanned == 0`: byte-identical to "a clean read proved the
        # library ends here", with a hundred unreadable sessions sitting past
        # it (R1b R2-3).
        return SessionListPage(tuple(metas), history_scanned=len(sdk_sessions))

    async def _session_meta_from_sdk_session(
        self,
        sdk_session: Any,
        *,
        external_session_id: str,
        force: bool,
    ) -> SessionMeta:
        session_id = stable_session_id(
            getattr(self.host, "session_namespace", self.host.connector_id),
            external_session_id,
        )
        title = _session_title(sdk_session)
        cwd = _string_attr(sdk_session, "cwd", "directory")
        ordering_time = _timestamp_from_epoch(
            _int_attr(sdk_session, "last_modified", "mtime", "updated_at")
            or _int_attr(sdk_session, "created_at")
        )
        sync_marker = _sync_marker(sdk_session)
        sync_key = _session_sync_key(external_session_id)
        previous_sync = await self.host.sync_state_read(sync_key)
        previous_marker = (
            previous_sync.get("marker") if isinstance(previous_sync, Mapping) else None
        )
        previous_cursor = cursor_from_state(
            await self.host.sync_state_read(history_cursor_key(external_session_id))
        )
        changed = force or previous_marker != sync_marker
        # A cursor written by an older projection cannot vouch for the current
        # projection's items — the terminal task fold is the first such change
        # — so its session must sync even when the transcript has not moved.
        # The rebuild writes the current version and this settles after one
        # pass: every later scan sees a current cursor again.
        projection_outdated = (
            previous_cursor is None
            or previous_cursor.projector_version != HISTORY_PROJECTION_VERSION
        )
        requires_timeline_sync = changed or projection_outdated
        sync_state = {
            "marker": sync_marker,
            "title": title,
            "cwd": cwd,
            "ordering_time": ordering_time,
            "session_id": session_id,
        }
        if requires_timeline_sync:
            self.sync_states.stage(
                external_session_id=external_session_id,
                sync_key=sync_key,
                state=sync_state,
            )
        return SessionMeta(
            session_id=session_id,
            external_session_id=external_session_id,
            runtime="claude",
            title=title,
            cwd=cwd,
            ordering_time=ordering_time,
            metadata={
                "source": "claude.session/list",
                "sync": {
                    "key": sync_key,
                    "marker": sync_marker,
                    "changed": changed,
                    "requires_timeline_sync": requires_timeline_sync,
                    "history_cursor_missing": previous_cursor is None,
                    "previous_marker": previous_marker,
                    # Whether the stored cursor was produced by an older
                    # projection (or is missing entirely). This is the natural
                    # signal a projection version bump leaves behind, and the
                    # connector's library-scan rotation reads it to decide when
                    # old sessions need a rebuild pass.
                    "projection_outdated": projection_outdated,
                },
                "sdk": _sdk_session_metadata(sdk_session),
            },
        )

    async def _history_snapshot(
        self,
        session_id: str,
        external_session_id: str,
        limit: int | None,
    ) -> RuntimeTimelineSnapshot:
        try:
            sdk = load_sdk(self.sdk_loader)
            info = await read_sdk_session_info(
                sdk,
                session_id=external_session_id,
            )
            messages = await read_sdk_session_messages(
                sdk,
                session_id=external_session_id,
            )
        except Exception:  # noqa: BLE001
            logger.exception(
                "Claude history snapshot failed external_session_id={}",
                external_session_id,
            )
            return RuntimeTimelineSnapshot(
                session_id=session_id,
                external_session_id=external_session_id,
                runtime="claude",
                items=(),
                complete=False,
                metadata={"source": "claude.session.history", "error": "read_failed"},
            )

        live_session = self.session_store.get(session_id, external_session_id)
        session = ClaudeSession(
            session_id=session_id,
            external_session_id=external_session_id,
            title=_session_title(info),
            cwd=_string_attr(info, "cwd", "directory"),
            ordering_time=_timestamp_from_epoch(
                _int_attr(info, "last_modified", "mtime", "updated_at")
                or _int_attr(info, "created_at")
            ),
            # The projection session must enrich usage exactly like the live
            # one: this snapshot's rows republish the same item ids the live
            # stream wrote (stable ids, last write wins), so without the
            # engine probe it would drop the calibrated `contextWindow` off
            # every settled row (live symptom, 2026-10-08).
            context_probe=(
                live_session.context_probe if live_session is not None else None
            ),
        )
        visible_messages = _without_maintenance_messages(messages)
        # The whole chain is in scope here, same as a first sync or a rebase, so
        # pending sends match against the latest occurrences instead of
        # claiming uuids that older published turns already own.
        client_message_matches = await _match_history_client_messages(
            session=session,
            messages=visible_messages,
            pending_messages=self.pending_messages,
            prefer_latest=True,
        )
        raw_scan = await _read_raw_transcript_scan_async(session)
        items = await asyncer.asyncify(_history_items_from_messages)(
            session,
            visible_messages,
            client_message_matches=client_message_matches,
            raw_scan=raw_scan,
            oracle=self.oracle,
            live_task_ids=self.live_task_ids(session) if self.live_task_ids else frozenset(),
            interrupted_turns=(
                live_session.interrupted_turn_ids if live_session is not None else None
            ),
            published_items=(
                dict(live_session.timeline_items) if live_session is not None else None
            ),
        )
        if limit is not None:
            items = items[-limit:] if limit > 0 else ()
        return RuntimeTimelineSnapshot(
            session_id=session_id,
            external_session_id=external_session_id,
            runtime="claude",
            items=items,
            complete=False,
            metadata={
                "source": "claude.session.history",
                "messageCount": len(messages),
                # The whole visible chain is the authority for the rows it
                # names; without this flag a missed old row is appended after
                # the newest one (2026-11-10).
                "windowOrder": True,
                "sdk": _sdk_session_metadata(info),
            },
        )

    async def _read_history_session_info(self, external_session_id: str) -> Any | None:
        try:
            sdk = load_sdk(self.sdk_loader)
            return await read_sdk_session_info(sdk, session_id=external_session_id)
        except Exception:  # noqa: BLE001
            logger.exception(
                "Claude history session state read failed external_session_id={}",
                external_session_id,
            )
            return None


def _adopt_published_turn_ids(
    session: ClaudeSession,
    rows: Sequence[RuntimeTimelineItem],
    published_items: Mapping[str, RuntimeTimelineItem] | None = None,
    turn_id_remap: dict[str, str] | None = None,
) -> list[RuntimeTimelineItem]:
    """Keep the turn id the live side already published for these rows.

    ``published_items`` is the LIVE session's row store. The sync paths
    project through a fresh read-only ``ClaudeSession`` whose
    ``timeline_items`` is empty, so without it this guard never fired in
    production (b1968 2026-12-04 08:07:20: a steer that ran as a provisional
    scheduled turn ``turn_claude_PhKdv3…`` was republished as 11 rows under
    the transcript id ``turn_claude_8f50e95d…``; the client split the step
    group and dropped the turn's footer). ``turn_id_remap`` collects every
    projected -> live re-key applied here, so the caller can keep the
    snapshot's ``lastTurnId`` and the rows on one id.

    ``ClaudeSessionStore.record_timeline_item`` stores every row the live
    projector publishes, so the history projection can tell which rows are
    already on the client. It must not re-key one: the client groups a step
    run by the declared ``turnId``, and a mid-session change splits one turn
    into two buckets — the page jumps by the height of the extra row (b1259
    02:26:32 items=8; b1278 10:05:55 items=5: rows unchanged, stepGroups ±1,
    content +46 retracted). The first publisher is the single source, so a
    divergence here is a projection rule that drifted: it is logged once and
    not applied.
    """

    store = session.timeline_items if published_items is None else published_items
    live_ids = {
        published.turn_id
        for row in rows
        if (published := store.get(row.id)) is not None
        and published.turn_id
    }
    if not live_ids:
        return list(rows)
    live_turn_id = min(live_ids)
    if len(live_ids) > 1:
        logger.warning(
            "Claude history turn id: published rows disagree session_id={} "
            "turn_ids={} items={}",
            session.session_id,
            sorted(live_ids),
            [row.id for row in rows],
        )
    if all(row.turn_id == live_turn_id for row in rows):
        return list(rows)
    logger.warning(
        "Claude history turn id diverged: kept the live id session_id={} "
        "live_turn_id={} projected_turn_ids={} items={}",
        session.session_id,
        live_turn_id,
        sorted(
            {row.turn_id for row in rows if row.turn_id} - {live_turn_id}
        ),
        [row.id for row in rows],
    )
    if turn_id_remap is not None:
        for row in rows:
            if row.turn_id and row.turn_id != live_turn_id:
                turn_id_remap.setdefault(row.turn_id, live_turn_id)
    return [
        row
        if row.turn_id == live_turn_id
        else replace(
            row,
            turn_id=live_turn_id,
            source={**row.source, "turnId": live_turn_id},
        )
        for row in rows
    ]


#: True once this process has logged a healthy resolution. One line per
#: process is the upgrade-compatibility proof; per-window lines are noise.
_BLOCK_ORDER_ACTIVE_LOGGED = False
#: The last conflict picture logged, deduped by its numbers.
_BLOCK_ORDER_CONFLICT_STATE: tuple[int, int, int] | None = None


def _note_block_order_resolution(
    ledger_count: int, resolved: int, conflicted: int
) -> None:
    """Log conflicts and the first healthy resolution — nothing else.

    A projection window is often partial: it can carry ledgers (the whole
    transcript's) while containing no anchor-bearing message, so
    ``resolved == 0`` is a NORMAL window, not an anomaly (2026-11-20 14:45：
    70/0 误报，全量离线核对同一会话 28/28 可归属). The only alarming state is
    a conflicting ledger (two different block orders for one message) — that
    is broken truth. A healthy resolution is logged once per process as the
    "resolver is alive" proof; empty/partial windows stay silent.
    """

    global _BLOCK_ORDER_ACTIVE_LOGGED, _BLOCK_ORDER_CONFLICT_STATE
    if conflicted:
        state = (ledger_count, resolved, conflicted)
        if state != _BLOCK_ORDER_CONFLICT_STATE:
            _BLOCK_ORDER_CONFLICT_STATE = state
            logger.warning(
                "claude block-order unresolved ledgers={} resolved={} conflicted={}",
                ledger_count,
                resolved,
                conflicted,
            )
        return
    if resolved and not _BLOCK_ORDER_ACTIVE_LOGGED:
        _BLOCK_ORDER_ACTIVE_LOGGED = True
        logger.info(
            "claude block-order resolver active ledgers={} resolved={}",
            ledger_count,
            resolved,
        )


def _message_block_orders(
    messages: tuple[Any, ...],
    raw_scan: RawTranscriptScan | None,
    raw_lines: tuple[str, ...],
) -> dict[str, MessageBlockOrder | None]:
    """Each assistant message's real block order, when its ledger proves one.

    Ledgers come from the raw transcript's ``api-request-blob`` lines (the
    scan caches them; tests may pass the raw lines directly). A ledger is
    attributed to a message id through an anchor claimed by exactly one
    message — a tool_use id, or a thinking block's signature / text hash that
    is not whitespace-only. A fingerprint two messages claim is dropped
    instead of last-wins: redacted thinking is written as a single space and
    reused thinking text recurs, so a shared fingerprint must never name a
    message. ``resolve_message_orders`` additionally requires a ledger's own
    tool ids to be anchored to that message. A message without a provable
    ledger is absent from the result (the projection declares nothing); a
    message whose ledgers disagree is present with ``None``.

    Claim counts span the ``messages`` window only. A non-blank thinking text
    (or a signature) that repeats solely outside the window, carried by a
    foreign ledger with no tool blocks, can still be adopted and fake a
    conflict; closing that needs a transcript-wide fingerprint census (not
    observed in production, 2026-12-05 review).

    Transcripts from CLI builds without the request ledger yield nothing:
    their rows keep no absolute index and the server orders by RBT — the same
    behaviour as before the index existed, never a guess (pp 2026-11-20).
    """

    ledgers = (
        raw_scan.block_order_ledgers
        if raw_scan is not None
        else blob_ledgers(raw_lines)
    )
    if not ledgers:
        _note_block_order_resolution(0, 0, 0)
        return {}
    owners: dict[tuple[str, str], set[str]] = {}
    for message in messages:
        mid = message_id(message)
        if not mid:
            continue
        for block in message_tool_blocks(message):
            if block.block_type == "tool_use" and block.tool_use_id:
                owners.setdefault(("tool", block.tool_use_id), set()).add(mid)
        for block in message_system_blocks(message):
            if block.block_type in REASONING_BLOCK_TYPES:
                # A redacted thinking block is written as " " and recurs
                # across messages; its text hash is not an identity
                # (2026-12-05: 16 messages shared it and every new one
                # adopted the older ledgers → phantom conflicts). An *empty*
                # text still falls back to the signature below and may
                # anchor.
                if isinstance(block.text, str) and block.text and not block.text.strip():
                    continue
                key = thinking_key(
                    (block.metadata or {}).get("signature"), block.text
                )
                if key is not None:
                    owners.setdefault(("thinking", key), set()).add(mid)
    # Exactly one claimant, or the fingerprint is not an identity.
    anchors = {
        key: next(iter(ids)) for key, ids in owners.items() if len(ids) == 1
    }
    orders = resolve_message_orders(anchors, ledgers)
    _note_block_order_resolution(
        len(ledgers),
        sum(1 for order in orders.values() if order is not None),
        sum(1 for order in orders.values() if order is None),
    )
    return orders


def _history_items_from_messages(
    session: ClaudeSession,
    messages: tuple[Any, ...],
    client_message_matches: Mapping[str, ClaudeClientMessageBinding] | None = None,
    tool_call_lookup: Mapping[str, ClaudePendingToolCall] | None = None,
    hidden_tool_use_ids: frozenset[str] | None = None,
    raw_lines: tuple[str, ...] = (),
    raw_scan: RawTranscriptScan | None = None,
    oracle: ClaudeSubagentOracle | None = None,
    live_task_ids: frozenset[str] = frozenset(),
    window_origin_uuid: str | None = None,
    turn_ids: Mapping[str, str] | None = None,
    interrupted_turns: set[str] | None = None,
    steering_native_ids: frozenset[str] = frozenset(),
    published_items: Mapping[str, RuntimeTimelineItem] | None = None,
    turn_id_remap: dict[str, str] | None = None,
) -> tuple[RuntimeTimelineItem, ...]:
    """Project one transcript window into timeline items.

    ``published_items`` is the live session's row store (see
    ``_adopt_published_turn_ids``); ``None`` falls back to
    ``session.timeline_items``. ``turn_id_remap`` receives the projected ->
    live turn re-keys that were applied.

    ``raw_lines`` (tests) and ``raw_scan`` (production, already cached) are
    alternative ways to supply the raw transcript facts; ``raw_scan`` wins when
    both are given.

    ``interrupted_turns`` carries the turns already known to be user-stopped
    (the session's in-process set, or markers found over the FULL chain). An
    incremental window can contain a stopped turn's last row without its
    marker; without this set the row would be republished unstamped and a
    concurrent live stamp would be lost.

    ``steering_native_ids`` names the transcript user messages whose row is a
    steer still queued for its turn (``ClaudeSession.pending_steers``). They
    publish as ``steeringUserMessage`` so the history scan and the live echo
    agree on the row's type; publishing one as an ordinary user prompt opened
    a turn the client never had, and the live correction retracted the
    finished turn's footer (pp 2026-11-23, session `sess_RRBf0biiw2g6WQ`).
    """

    if raw_scan is None and raw_lines:
        raw_scan = scan_raw_transcript(raw_lines)
    projector = ClaudeMessageProjector(
        tool_call_lookup=tool_call_lookup,
        hidden_tool_use_ids=hidden_tool_use_ids,
        tool_result_metadata=(
            raw_scan.tool_result_metadata if raw_scan is not None else None
        ),
    )
    raw_notices = _raw_history_notices(
        messages, raw_scan, window_origin_uuid=window_origin_uuid
    )
    if turn_ids is None:
        turn_ids = _history_turn_ids(messages, raw_scan)
    # A /compact rewrites the SDK chain: the dispatch of a still-open Agent
    # task can fall out of every message the view still returns, leaving its
    # terminal notice with no task -> card join. The raw transcript keeps the
    # dispatch and receipt rows, so the fold rebuilds the same call the view
    # would have handed it. Only the fold's lookup is widened — the projector
    # keeps the window's own lookup so no out-of-window call is minted into a
    # row.
    scan_calls: dict[str, ClaudePendingToolCall] = {}
    scan_history: dict[str, tuple[tuple[int, ClaudeTaskEvent], ...]] = {}
    if raw_scan is not None:
        scan_calls = _raw_scan_calls(session, raw_scan, turn_ids=turn_ids)
        scan_history = _raw_scan_notice_history(raw_scan, scan_calls)
    fold_lookup = tool_call_lookup
    if scan_calls:
        merged_lookup = dict(tool_call_lookup or {})
        for tool_use_id, call in scan_calls.items():
            merged_lookup.setdefault(tool_use_id, call)
        fold_lookup = merged_lookup
    notification_folds = _agent_task_notification_folds(
        session,
        messages,
        fold_lookup,
        raw_notices=raw_notices,
        scan_history=scan_history,
        scan_root_ids=frozenset(scan_calls),
        turn_ids=turn_ids,
    )
    items: list[RuntimeTimelineItem] = []
    matches = client_message_matches or {}
    stopped_turns = set(interrupted_turns or ())
    # The absolute block index must come from the message's assembled content
    # array, never from line order: the transcript writes one block per line in
    # block COMPLETION order, and on the OpenAI-format channel a tool call
    # completes before the text it follows — deriving the index from that order
    # inverted every text+tool message and let the repair move the tool rows
    # above the body (pp 2026-11-20). The assembled arrays live in the CLI's
    # request ledger; `_message_block_orders` attributes them to message ids by
    # unique anchors and returns nothing for a message it cannot prove
    # (宁缺勿假 — the server then falls back to RBT).
    block_orders = _message_block_orders(messages, raw_scan, raw_lines)
    for index, message in enumerate(messages):
        role = message_role(message)
        text = message_text(message)
        native_id = message_id(message)
        block_order = (
            block_orders.get(native_id)
            if role == "assistant" and native_id is not None
            else None
        )
        synthetic_control = is_synthetic_control_message(message)
        turn_id = turn_ids.get(_history_turn_key(message))
        if turn_id is None:
            # Unreachable for a message this function was given (the mapping
            # is built from the same chain), kept as a hard fallback so a
            # future caller passing a foreign mapping never mints None ids.
            turn_id = _history_turn_id(
                _history_user_turn_seed(message) or "initial"
            )
        if is_interrupted_request_message(message):
            # The marker inherits the preceding prompt's turn id (synthetic
            # control never starts a turn), so the fact lands on the turn the
            # user actually stopped.
            stopped_turns.add(turn_id)
        message_start = len(items)
        items.extend(
            projector.tool_items_for_message(
                session=session,
                turn_id=turn_id,
                message=message,
                # The message's real block order from its request ledger —
                # None when the transcript cannot prove it (pp 2026-11-20).
                block_order=block_order,
            )
        )
        items.extend(
            projector.system_items_for_message(
                session=session,
                turn_id=turn_id,
                message=message,
                event="claude.history.system",
                block_order=block_order,
            )
        )
        client_message = matches.get(native_id or "")
        visible_text = client_message.text if client_message is not None else text
        if role == "user" and client_message is None and visible_text:
            attachment_base = attachment_echo_base_text(visible_text)
            if attachment_base is not None:
                visible_text = attachment_base
        keep_message_item = not (
            synthetic_control
            or role not in {"user", "assistant", "system"}
            or (
                not visible_text
                and not (client_message is not None and client_message.attachments)
            )
        )
        if keep_message_item:
            # A steer the runtime wrote into the transcript: either still
            # queued (`steering_native_ids`) or already read, in which case
            # the persisted client-message binding remembers that it was a
            # steer. The live echo publishes this item as a steering row;
            # typing it as a user prompt here would flip the client's turn
            # boundary twice (see the docstring).
            is_steering = role == "user" and (
                native_id in steering_native_ids
                or (client_message is not None and client_message.steering)
            )
            items.append(
                projector.message_item(
                    session=session,
                    turn_id=turn_id,
                    role=role,
                    text=visible_text,
                    event=(
                        "claude.turn.steer"
                        if is_steering
                        else f"claude.history.{role}"
                    ),
                    native_item_id=native_id or f"history_{index}",
                    native_item_type="steeringUserMessage" if is_steering else None,
                    item_id=(
                        client_message.platform_item_id
                        if client_message is not None
                        else None
                    ),
                    client_message_id=(
                        client_message.client_message_id
                        if client_message is not None
                        else None
                    ),
                    attachments=(
                        client_message.attachments if client_message is not None else ()
                    ),
                    # The transcript's assistant message carries the per-call
                    # usage; attaching it here makes a replayed item converge
                    # with the live one, which published the same numbers under
                    # the same stable id (the main chain's context stays
                    # measurable on old sessions too). Non-assistant roles never
                    # carry usage. The transcript's own `message.model` is the
                    # model fallback; the session's engine probe, when it has
                    # landed, overrides it.
                    usage=message_usage(message) if role == "assistant" else None,
                    usage_model=message_model(message) if role == "assistant" else None,
                    # The body's absolute block index: the first text block of
                    # the message's assembled content array, when its ledger
                    # proved one (pp 2026-11-20). Otherwise nothing is declared.
                    content_block_index=(
                        block_order.first_text_index
                        if block_order is not None
                        else None
                    ),
                    content_block_index_source=(
                        "message"
                        if block_order is not None
                        and block_order.first_text_index is not None
                        else None
                    ),
                )
            )
        # The live projector is the first publisher of these rows; a history
        # sync may re-project them (a settled tool, a finalised message) but
        # must not re-key the turn under the client (see the helper's note).
        items[message_start:] = _adopt_published_turn_ids(
            session, items[message_start:], published_items, turn_id_remap
        )
    missing_start = len(items)
    items.extend(
        projector.missing_history_tool_result_items(
            session=session,
            interrupted_turns=stopped_turns,
        )
    )
    items[missing_start:] = _adopt_published_turn_ids(
        session, items[missing_start:], published_items, turn_id_remap
    )
    # The folds come last so the dedupe merge below never lets the synthetic
    # "no tool result was recorded" row — minted for a dispatch whose receipt
    # has not been written yet — clobber the terminal overlay with its
    # boilerplate: last writer wins, and the notice is the last true writer.
    for index in sorted(notification_folds):
        for fold in notification_folds[index]:
            fold_start = len(items)
            with override_raw_scan(session, raw_scan):
                items.extend(
                    projector.fold_agent_task_items(
                        session,
                        tool_use_id=fold.tool_use_id,
                        overlay=fold.overlay,
                        status=fold.status,
                        base=fold.base,
                        turn_id=fold.turn_id,
                    )
                )
            items[fold_start:] = _adopt_published_turn_ids(
                session, items[fold_start:], published_items, turn_id_remap
            )
    # A sub-agent child keeps its Agent card's turn (pp 2026-12-04): rows a
    # live in-turn projection stamped with a newer main turn are re-keyed to
    # the card's, in the snapshot and therefore on the client.
    resequenced = _resequence_history_items(
        adopt_parent_turns(_dedupe_history_items(items), session.timeline_items)
    )
    if oracle is None:
        result = resequenced
    else:
        raw_participation = participation_times_ms(raw_scan) if raw_scan else {}
        result = _apply_oracle_closures(
            session,
            resequenced,
            messages=messages,
            raw_notices=raw_notices,
            # R1 P1-1: the newest survival evidence, not the dispatch receipt alone.
            # A SendMessage resume leaves the receipt sitting at the original
            # dispatch, so anchoring there makes the history rebuild close a task
            # that was re-driven five minutes ago (the P9 false close the live
            # sweep already avoids). `participation_times_ms` is the live side's
            # own helper, so both sides now judge the same engine facts the same
            # way, and the anchor only ever moves newer — the conservative
            # direction for a ceiling.
            raw_receipt_times=raw_participation,
            # R1c R3-2: which of those anchors the scan can tie to a real dispatch
            # call. Only those keep the fold from overruling them with the message
            # view; a bare `tool_result` anchor (F5) is still an anchor, it just is
            # not the engine's word about which call it answered.
            verified_dispatch_roots=(
                verified_dispatch_tasks(raw_scan) if raw_scan else frozenset()
            ),
            # ...and the ceiling reads the raw transcript's own times, with no
            # message-view supplement at all: for a hard closure a newer mention
            # from free text is not a tie to be broken, it is the closure deferred.
            raw_ceiling_times=raw_participation,
            oracle=oracle,
            live_task_ids=live_task_ids,
        )
    return _mark_interrupted_history_turns(result, stopped_turns)


def _mark_interrupted_history_turns(
    items: tuple[RuntimeTimelineItem, ...],
    interrupted_turns: set[str],
) -> tuple[RuntimeTimelineItem, ...]:
    """Stamp each stopped turn's last main row with the turn-level flag.

    The CLI's marker message produces no item of its own (it is synthetic
    control), so the fact has to ride a row that a rebuild will keep writing.
    The last main-agent row is both that carrier and the notice's anchor; a
    child row is skipped because the chat timeline never draws it.
    """

    if not items or not interrupted_turns:
        return items
    indices_by_turn: dict[str, list[int]] = {}
    for index, item in enumerate(items):
        if item.turn_id in interrupted_turns and is_main_timeline_item(item):
            indices_by_turn.setdefault(item.turn_id, []).append(index)
    if not indices_by_turn:
        return items
    marked = list(items)
    for indices in indices_by_turn.values():
        # A stop discards the CLI's aborted `tool_result` frame, so the
        # transcript can hold a tool_use with no result at all. Projecting that
        # as `running` would republish the live `failed` row as active on every
        # resync — the interrupted step row came back to life minutes later
        # (device 2026-11-14). The turn is known stopped; nothing in it is
        # running, so the missing result is terminal here too.
        for index in indices:
            if marked[index].type == "tool" and marked[index].status == "running":
                marked[index] = _failed_tool_item(marked[index])
        anchor = _interrupted_anchor_index(items, indices)
        marked[anchor] = mark_turn_interrupted(marked[anchor])
    return tuple(marked)


def _failed_tool_item(item: RuntimeTimelineItem) -> RuntimeTimelineItem:
    """Close a tool row the stopped turn never got a result for."""

    return replace(
        item,
        status="failed",
        revision=item.revision + 1,
        content_hash=timeline_content_hash(
            item_type=item.type,  # type: ignore[arg-type]
            status="failed",  # type: ignore[arg-type]
            role=item.role,  # type: ignore[arg-type]
            content=item.content,
        ),
    )


def _interrupted_anchor_index(
    items: tuple[RuntimeTimelineItem, ...],
    indices: list[int],
) -> int:
    """Pick the row the client draws last for one stopped turn.

    List position is not drawing order here: the projection appends a
    message's tool rows before the message row itself, while the client draws
    the text block first and the tool block after it (as its own step group).
    Stamping the message row then puts the notice between the text and the
    step group it belongs under (device 2026-11-14: the card sat above the
    running-command row it should have followed).

    Within the turn's last message, a tool row that declares that message as
    its ``nativeMessageId`` is the visually-last block — assistant messages
    put tool blocks after text. A text-only message keeps itself, and a turn
    with neither falls back to the list's last row.
    """

    last_message = None
    for index in indices:
        if items[index].type == "message":
            last_message = index
    if last_message is not None:
        native_message_id = items[last_message].source.get("itemId")
        tool_indices = [
            index
            for index in indices
            if items[index].type == "tool"
            and items[index].source.get("nativeMessageId") == native_message_id
        ]
        if tool_indices:
            return max(
                tool_indices,
                key=lambda index: (
                    items[index].source.get("blockIndex") or 0,
                    items[index].order_seq,
                ),
            )
    return indices[-1]


def _apply_oracle_closures(
    session: ClaudeSession,
    items: tuple[RuntimeTimelineItem, ...],
    *,
    messages: tuple[Any, ...],
    raw_notices: tuple[tuple[int, ClaudeTaskEvent], ...],
    raw_receipt_times: Mapping[str, int] | None = None,
    verified_dispatch_roots: frozenset[str] = frozenset(),
    raw_ceiling_times: Mapping[str, int] | None = None,
    oracle: ClaudeSubagentOracle,
    now_ms: int | None = None,
    live_task_ids: frozenset[str] = frozenset(),
) -> tuple[RuntimeTimelineItem, ...]:
    """Close every still-open card the engine can prove finished (R1/R2).

    The history fold is the last writer for a rebuild: it republishes each card
    with the state the transcript names. Where the transcript says nothing —
    a completion the SDK view dropped, or a task killed under the process — the
    card stays running, and this pass consults the subagent-transcript oracle to
    finish it. Only a justified closure is published; a card the oracle leaves
    running is returned untouched (idempotent with the history sync's own
    no-change comparison).
    """

    resolved_now_ms = now_ms if now_ms is not None else int(oracle.clock() * 1000)
    terminal_by_task = _history_terminal_events(messages, raw_notices)
    receipt_age_by_task = _history_receipt_ages(
        messages,
        now_ms=resolved_now_ms,
        raw_receipt_times=raw_receipt_times,
        verified_dispatch_roots=verified_dispatch_roots,
    )
    # R1c: the ceiling's anchor, from the raw transcript alone. The age above is
    # what the never-started grace and the F4 arbitration judge on; this is the
    # age the hard ceiling judges on, because for that rule a newer bogus anchor
    # is not a harmless tie — it defers the closure for as long as the session
    # keeps being written.
    ceiling_age_by_task = (
        {
            task_id: max((resolved_now_ms - time_ms) / 1000.0, 0.0)
            for task_id, time_ms in raw_ceiling_times.items()
        }
        if raw_ceiling_times is not None
        else None
    )
    closed: list[RuntimeTimelineItem] = []
    for item in items:
        content = item.content
        if item.type != "tool" or content.get("kind") != "agent_call":
            closed.append(item)
            continue
        already_terminal = item.status in AGENT_CARD_TERMINAL_STATUSES
        agents = content.get("agents")
        if not isinstance(agents, Mapping):
            closed.append(item)
            continue
        task_ids = tuple(
            str(agent_id)
            for agent_id in agents
            if isinstance(agent_id, str) and agent_id
        )
        if not task_ids:
            closed.append(item)
            continue
        if already_terminal:
            # A card the transcript already closed (a live/wire outcome) must
            # never be walked back by a file-staleness judgement; only a
            # terminal notice may annotate a closed card, and it does not
            # change the status. This is the provenance pass, not a closure.
            verdicts = {
                task_id: verdict
                for task_id, verdict in _card_oracle_verdicts(
                    oracle,
                    task_ids=task_ids,
                    session=session,
                    terminal_by_task=terminal_by_task,
                    receipt_age_by_task=receipt_age_by_task,
                    ceiling_age_by_task=ceiling_age_by_task,
                    now_ms=resolved_now_ms,
                    live_task_ids=live_task_ids,
                ).items()
                if verdict.closed_by == "terminalNotice"
            }
            if not verdicts:
                closed.append(item)
                continue
            best = _best_closure_verdict(verdicts)
            new_content = _evidence_closed_content(
                content,
                verdicts=verdicts,
                closed_by=best.closed_by,
                end_time_ms=best.end_time_ms,
            )
            new_status = item.status
        else:
            # A closure needs EVERY open task judged (F1/F6): a sibling the
            # oracle declines (a fresh file, a live task) keeps the whole card
            # open, so a running task is never hidden behind a dead sibling's
            # closure.
            open_task_ids = open_agent_task_ids(agents)
            if not open_task_ids:
                # Every entry is status-less or unknown while the card is not
                # terminal: nothing vouches for liveness, so judge the tasks
                # nothing else would settle instead of stranding the card (N3).
                # Entries that already name a terminal outcome are left out —
                # re-judging them from a file could only walk a finished task
                # backwards.
                open_task_ids = frozenset(
                    task_id
                    for task_id in task_ids
                    if agent_task_terminal_status(
                        _agent_entry_status(agents.get(task_id))
                    )
                    is None
                )
            if not open_task_ids or open_task_ids & live_task_ids:
                closed.append(item)
                continue
            verdicts = _card_oracle_verdicts(
                oracle,
                task_ids=tuple(open_task_ids),
                session=session,
                terminal_by_task=terminal_by_task,
                receipt_age_by_task=receipt_age_by_task,
                ceiling_age_by_task=ceiling_age_by_task,
                now_ms=resolved_now_ms,
                live_task_ids=live_task_ids,
            )
            if len(verdicts) != len(open_task_ids):
                closed.append(item)
                continue
            best = _best_closure_verdict(verdicts)
            if best is None:
                closed.append(item)
                continue
            new_content = _evidence_closed_content(
                content,
                verdicts=verdicts,
                closed_by=best.closed_by,
                end_time_ms=best.end_time_ms,
            )
            new_status = resolve_agent_card_status(item.status, best.closure_status)
        # Provenance rides flat on the content, exactly like the live fold's
        # own metadata (`closedByEvidence`/`endTime` are free JSON keys the
        # client reads beside `kind`), so a history rebuild and the live
        # projection publish one content shape. The per-task agents map is
        # rewritten too — judged tasks only — so a card judged finished stops
        # claiming `running` while an untouched sibling keeps its state.
        if new_status == item.status and dict(new_content) == dict(content):
            closed.append(item)
            continue
        closed.append(
            replace(
                item,
                status=new_status,
                content=new_content,
                content_hash=timeline_content_hash(
                    item_type="tool",
                    status=new_status,
                    role=item.role,
                    content=new_content,
                ),
            )
        )
    return tuple(closed)


def _card_oracle_verdicts(
    oracle: ClaudeSubagentOracle,
    *,
    task_ids: Sequence[str],
    session: ClaudeSession,
    terminal_by_task: Mapping[str, tuple[int | None, ClaudeTaskEvent]],
    receipt_age_by_task: Mapping[str, float],
    ceiling_age_by_task: Mapping[str, float] | None = None,
    now_ms: int | None = None,
    live_task_ids: frozenset[str] = frozenset(),
) -> dict[str, Any]:
    """One evidence verdict per judged task; declined tasks are absent.

    ``live_task_ids`` are the tasks the live transport still vouches for (F2):
    they are never judged, so a card with a live task can never be closed by a
    stale sibling's verdict. A task in that set is `attached` as well — the
    connector is driving its process — so even its own file silence cannot
    close it (a terminal notice still can).

    ``ceiling_age_by_task`` is the age ceiling's own anchor (R1c): the one the
    raw transcript vouches for, without the free-text supplement the other two
    rules tolerate. A task it has no entry for gets no ceiling judgement rather
    than a borrowed one.
    """

    verdicts: dict[str, Any] = {}
    for task_id in sorted(task_ids):
        if task_id in live_task_ids:
            continue
        terminal = terminal_by_task.get(task_id)
        verdict = oracle.evidence(
            task_id=task_id,
            external_session_id=session.external_session_id,
            cwd=session.cwd,
            terminal_events=(terminal,) if terminal is not None else (),
            receipt_age_seconds=receipt_age_by_task.get(task_id),
            ceiling_age_seconds=(ceiling_age_by_task or {}).get(task_id),
            ceiling_anchored=ceiling_age_by_task is not None,
            attached_live=task_id in live_task_ids,
            now_ms=now_ms,
        )
        if verdict is not None:
            verdicts[task_id] = verdict
    return verdicts


def _best_closure_verdict(verdicts: Mapping[str, Any]) -> Any | None:
    if not verdicts:
        return None
    return max(
        verdicts.values(),
        key=lambda verdict: _closure_rank(
            (
                verdict.closure_status,
                verdict.closed_by,
                verdict.end_time_ms,
                None,
            )
        ),
    )


def _agent_entry_status(entry: Any) -> str | None:
    """The wire status of one agents-map entry, when it names one."""

    if not isinstance(entry, Mapping):
        return None
    status = entry.get("status")
    return status if isinstance(status, str) and status else None


def _evidence_closed_content(
    content: Mapping[str, Any],
    *,
    verdicts: Mapping[str, Any],
    closed_by: str,
    end_time_ms: int | None,
) -> dict[str, Any]:
    """Rewrite a history card's content for an evidence closure.

    Mirrors the live sweep's ``_apply_evidence_closure``: the judged tasks'
    agents entries carry their own closure status so the panel stops showing
    ``running``, while any *unjudged* sibling entry rides through untouched
    (F6). ``closedByEvidence``/``endTime`` ride flat beside ``kind``.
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


def _history_terminal_events(
    messages: tuple[Any, ...],
    raw_notices: tuple[tuple[int, ClaudeTaskEvent], ...],
) -> dict[str, tuple[int | None, ClaudeTaskEvent]]:
    """The latest terminal notice per task id, SDK-visible and raw alike."""

    best: dict[str, tuple[int | None, ClaudeTaskEvent]] = {}

    def consider(task_id: str, time_ms: int | None, event: ClaudeTaskEvent) -> None:
        current = best.get(task_id)
        if current is None or (time_ms or -1) >= (current[0] or -1):
            best[task_id] = (time_ms, event)

    for message in messages:
        if not is_task_notification_message(message):
            continue
        time_ms = _message_timestamp_ms(message)
        for event in task_events_from_notification_text(
            message_text(message), timestamp_ms=time_ms
        ):
            consider(event.task_id, event.end_time, event)
    for _, event in raw_notices:
        consider(event.task_id, event.end_time, event)
    return best


_AGENT_ID_RE = re.compile(r"agentId:\s*([0-9a-zA-Z]+)")


def _history_receipt_ages(
    messages: tuple[Any, ...],
    *,
    now_ms: float,
    raw_receipt_times: Mapping[str, int] | None = None,
    verified_dispatch_roots: frozenset[str] = frozenset(),
) -> dict[str, float]:
    """The age (in seconds) of a task's newest agentId receipt in the transcript.

    The CLI writes the receipt — with the task's ``agentId`` — into the
    transcript when the Agent call is dispatched (an ``async_launched`` launch
    records the id immediately). Its wall-clock stamp is the closest thing the
    transcript has to a launch time, so the age of the newest such row feeds the
    never-started grace. ``now_ms`` is supplied by the caller (the oracle's own
    clock) so the age stays injectable.

    The raw transcript's receipt times are the primary source and the SDK
    message view is the supplement (F5): the SDK's messages carry no timestamps
    at all, so before this the age was unknowable and the never-started closure
    unreachable on real data.

    Who wins when both surfaces have an anchor is decided by PROVENANCE, not by
    order (R1c R3-2). A message is free text: an assistant can quote
    ``agentId: <task>`` in a sentence about an old run without the task being
    alive, and the fold used to take the newest mention per task, so one stray
    sentence re-stamped the clock of a task that died a day ago. R1b closed that
    by making the scanner absolute — which is one way too far, because the
    scanner's anchor is not always the better evidence. Where the raw file has
    only a bare ``tool_result`` (F5's shape, its call row trimmed away) nothing
    ties that anchor to a call, and a genuinely newer receipt in the message
    view was discarded in favour of a stale one: a task that launched five
    minutes ago was closed on a 26-hour-old echo.

    So a scanner anchor whose roots the scan verified against a real dispatch
    call keeps it — that is the engine's own word, and the rule R1b wanted. Any
    other scanner anchor yields to a strictly newer message-view receipt. Only
    *newer* mentions displace one, so this can move an anchor later (deferring a
    judgement, the direction that cannot lie about a live agent) and never
    manufacture an older launch.
    """

    newest_ms: dict[str, int] = {
        task_id: time_ms for task_id, time_ms in (raw_receipt_times or {}).items()
    }
    for message in messages:
        text = message_text(message)
        if not text or "agentId" not in text:
            continue
        time_ms = _message_timestamp_ms(message)
        if time_ms is None:
            continue
        for match in _AGENT_ID_RE.finditer(text):
            task_id = match.group(1)
            current = newest_ms.get(task_id)
            if current is not None and (
                task_id in verified_dispatch_roots or time_ms <= current
            ):
                # The scanner's own verified receipt, or nothing newer to say:
                # either way the anchor stands.
                continue
            newest_ms[task_id] = time_ms
    return {
        task_id: max((now_ms - time_ms) / 1000.0, 0.0)
        for task_id, time_ms in newest_ms.items()
    }


def _closure_rank(candidate: tuple[str, str, int | None, str | None]) -> tuple[int, int]:
    return closure_rank(candidate[0])


@dataclass(frozen=True, slots=True)
class _AgentTaskNotificationFold:
    """One final history-derived state for an Agent card in this window."""

    tool_use_id: str
    overlay: ClaudeAgentTaskOverlay
    status: str | None
    base: AgentCallToolContent | None
    turn_id: str | None


def _raw_scan_calls(
    session: ClaudeSession,
    scan: RawTranscriptScan,
    *,
    turn_ids: Mapping[str, str] | None = None,
) -> dict[str, ClaudePendingToolCall]:
    """Rebuild dispatch calls from rows the compacted message view lost.

    ``/compact`` restarts the SDK chain at a summary, so a task dispatched
    before the boundary has no call row left in the message view — its
    terminal notice then resolves against no root and is dropped. The scan
    retains the verified dispatch row and its receipt (``dispatch_records``),
    which are exactly the two rows the message view would have contributed;
    rebuilding them through the same ``_history_tool_call_context`` keeps the
    history fold's content identical to the live projection's.
    """

    rows: list[Any] = []
    for tool_use_id in sorted(scan.dispatch_records):
        dispatch_row, result_row = scan.dispatch_records[tool_use_id]
        rows.append(dispatch_row)
        if result_row is not None:
            rows.append(result_row)
    if not rows:
        return {}
    calls, _ = _history_tool_call_context(
        session, tuple(rows), turn_ids=turn_ids
    )
    resolved: dict[str, ClaudePendingToolCall] = {}
    for tool_use_id, call in calls.items():
        if (
            tool_use_id not in scan.verified_dispatch_ids
            or call.block.tool_name != DISPATCH_TOOL_NAME
        ):
            continue
        dispatch_row = scan.dispatch_records.get(tool_use_id, (None, None))[0]
        raw_uuid = (
            dispatch_row.get("uuid") if isinstance(dispatch_row, Mapping) else None
        )
        row_uuid = raw_uuid if isinstance(raw_uuid, str) and raw_uuid else None
        seed = scan.turn_seeds.get(row_uuid) if row_uuid is not None else None
        # A dispatch the visible chain no longer contains (compacted away, or
        # an incremental window that starts after it) has no turn in
        # ``turn_ids``: the fallback above would hash the dispatch message id
        # (or ``initial``) and publish the card under a turn id no neighbour
        # carries — the client then flushes a step run at the card and one
        # turn shows as three one-line rows (pp 2026-11-18). The raw walk
        # knows the real seed, so the card keeps the turn it was dispatched
        # in.
        if seed is not None and (turn_ids or {}).get(
            _history_turn_key(dispatch_row)
        ) is None:
            call = replace(call, turn_id=_scan_turn_id(seed))
        resolved[tool_use_id] = call
    return resolved


def _scan_turn_id(seed: str) -> str:
    """The turn id a raw-walk seed names, in ``_history_turn_ids``' format."""

    if seed.startswith("scheduled@"):
        return _history_turn_id(f"scheduled:{seed.split('@', 1)[1]}")
    return _history_turn_id(seed)


def scheduled_anchor_from_scan(scan: RawTranscriptScan | None) -> str | None:
    """The turn id of the newest user-less turn, as the transcript records it.

    A user-less (scheduled / background-wake) turn is anchored on the FIRST
    assistant message after its boundary — the history rule. The live reader
    normally sees that frame first and hashes the same id; this resolver is
    the truth for the cases where it did not (a maintenance response consumed
    the frame, a reconnect joined mid-turn). The raw walk already carries the
    rule: ``turn_seeds`` maps each assistant row to the seed of its turn, a
    scheduled turn's seed being the first assistant's ``message.id`` — with
    the same fallbacks as the SDK walk (row uuid, then the line-derived
    ``scheduled:<line>``).

    Returns ``None`` when the newest turn is not user-less (the walk never
    opened it as one) or when the transcript names no boundary/row yet — the
    caller then keeps today's behavior.
    """

    if scan is None:
        return None
    boundary_lines = list(scan.scheduled_boundary_lines)
    boundary_lines.extend(scan.injected_prompt_rows.values())
    if not boundary_lines:
        return None
    boundary = max(boundary_lines)
    latest_line: int | None = None
    latest_seed: str | None = None
    for row_uuid, line in scan.uuid_line_index.items():
        if line <= boundary:
            continue
        seed = scan.turn_seeds.get(row_uuid)
        if seed is None:
            continue
        if latest_line is None or line > latest_line:
            latest_line, latest_seed = line, seed
    if latest_seed is None:
        return None
    if latest_seed not in scan.scheduled_turn_seeds:
        # The newest turn in the transcript is a real user prompt (the walk
        # never opened it as user-less). A scheduled mint has no rows of its
        # own yet, so it must not adopt that turn's id.
        return None
    return _scan_turn_id(latest_seed)


async def resolve_scheduled_turn_anchor(session: ClaudeSession) -> str | None:
    """Resolve a user-less mint's turn id from the transcript, off the loop.

    The scan service caches by file version and single-flights per lane, so
    the common case — a wake turn right after a settle sync — is a stat plus
    the already-parsed scan, never a second full read.
    """

    scan = await _read_raw_transcript_scan_async(session, priority="foreground")
    return scheduled_anchor_from_scan(scan)


def scan_agent_call_cards(
    session: ClaudeSession,
    scan: RawTranscriptScan | None,
) -> tuple[ClaudeAgentCallCard, ...]:
    """Cards the raw transcript alone can justify, for the evidence sweep.

    A card stranded across a restart never re-enters the connector's in-memory
    timeline, and the sweep's traversal set *is* that timeline — so the one
    surface that still knows the task is the raw transcript. Every fact the
    judgment needs is there: the verified dispatch, its launch receipt, the
    task's notices. Each task with exactly one verified dispatch root becomes
    a candidate card; the caller's oracle still decides whether it closes, and
    an ambiguous or unverified lineage produces nothing (宁缺勿假).

    The card is built ``running`` on purpose: the sweep publishes only a
    judgment, never a "running" card it invented, and the oracle's verdict is
    what gives the closure its status and provenance. Summary/usage from the
    task's own notices are carried as overlay state (the live fold accumulates
    them the same way) so a closure does not publish a thinner card than the
    live path would have.
    """

    if scan is None:
        return ()
    calls = _raw_scan_calls(session, scan)
    if not calls:
        return ()
    cards: list[ClaudeAgentCallCard] = []
    for task_id in sorted(scan.dispatch_roots):
        roots = scan.dispatch_roots[task_id]
        if len(roots) != 1:
            continue
        tool_use_id = next(iter(roots))
        call = calls.get(tool_use_id)
        if call is None:
            continue
        overlay = ClaudeAgentTaskOverlay()
        for notice in sorted(scan.notices, key=lambda item: item.line_index):
            if notice.event.task_id != task_id:
                continue
            part, _ = agent_task_overlay_for_event(notice.event)
            if part.summary is not None:
                overlay.summary = part.summary
            overlay.usage.update(part.usage)
        receipt_ms = scan.receipt_times_ms.get(task_id)
        cards.append(
            ClaudeAgentCallCard(
                turn_id=call.turn_id,
                content=synthesized_agent_call_content(session, call),
                overlay=overlay,
                status="running",
                tool_use_id=tool_use_id,
                session_id=session.session_id,
                native_message_id=call.block.native_message_id,
                launched_at=(receipt_ms / 1000.0) if receipt_ms else None,
            )
        )
    return tuple(cards)


def _raw_scan_notice_history(
    scan: RawTranscriptScan,
    scan_calls: Mapping[str, ClaudePendingToolCall],
) -> dict[str, tuple[tuple[int, ClaudeTaskEvent], ...]]:
    """Every notice the scan saw for a task whose root it resolved, in order.

    The window admits only notices written after its origin, so a closure
    rebuilt from a scan-resolved root would otherwise publish a card without
    the summary and usage an earlier completion had already put on it (the
    live fold accumulates those across events; a history rebuild must reach
    the same content shape). These are merged *under* the window's own state,
    never used to choose the status.
    """

    if not scan_calls:
        return {}
    task_ids = {
        task_id
        for task_id, roots in scan.dispatch_roots.items()
        if roots & scan_calls.keys()
    }
    if not task_ids:
        return {}
    grouped: dict[str, list[tuple[int, ClaudeTaskEvent]]] = {}
    for notice in scan.notices:
        task_id = notice.event.task_id
        if task_id not in task_ids:
            continue
        grouped.setdefault(task_id, []).append((notice.line_index, notice.event))
    return {
        task_id: tuple(sorted(entries, key=lambda item: item[0]))
        for task_id, entries in grouped.items()
    }


def _agent_task_notification_folds(
    session: ClaudeSession,
    messages: tuple[Any, ...],
    tool_call_lookup: Mapping[str, ClaudePendingToolCall] | None,
    *,
    raw_notices: tuple[tuple[int, ClaudeTaskEvent], ...] = (),
    scan_history: Mapping[str, tuple[tuple[int, ClaudeTaskEvent], ...]] | None = None,
    scan_root_ids: frozenset[str] = frozenset(),
    turn_ids: Mapping[str, str] | None = None,
) -> dict[int, list[_AgentTaskNotificationFold]]:
    """Resolve transcript terminal/resume events through Agent task-id lineage.

    A terminal wrapper can point at the original Agent call, at a SendMessage
    that resumes it, or contain only one or more task ids after session teardown.
    The stable join is task id ↔ receipt agentId ↔ SendMessage input.to. Unknown
    or conflicting links fail closed; no id is guessed from summary text.

    ``raw_notices`` are terminal notices the SDK message view dropped (R1): the
    CLI persists some completions only as ``queue-operation`` rows, so they are
    read from the raw transcript and merged here at their true position. A task
    whose notice reached the fold from either surface closes the same way.

    ``scan_root_ids`` names the roots this window only knows through the raw
    transcript (``_raw_scan_calls``); for those, ``scan_history`` merges the
    task's earlier notices *under* the window's state so a closure keeps the
    accumulated summary/usage instead of publishing a thin card.
    """

    calls = dict(tool_call_lookup or {})
    window_calls, _ = _history_tool_call_context(
        session, messages, turn_ids=turn_ids
    )
    for tool_use_id, call in window_calls.items():
        existing = calls.get(tool_use_id)
        if existing is None or (
            existing.result_block is None and call.result_block is not None
        ):
            calls[tool_use_id] = call

    root_calls = {
        tool_use_id: call
        for tool_use_id, call in calls.items()
        if call.block.tool_name == "Agent"
    }
    task_roots: dict[str, set[str]] = {}
    for tool_use_id, call in root_calls.items():
        task_id = _agent_task_id_from_receipt(call)
        if task_id is not None:
            task_roots.setdefault(task_id, set()).add(tool_use_id)

    notices: list[tuple[int, ClaudeTaskEvent]] = list(raw_notices)
    send_messages: list[tuple[int, str, str]] = []
    child_activity: list[tuple[int, str]] = []
    for index, message in enumerate(messages):
        parent_tool_use_id = _string_attr(
            message, "parent_tool_use_id", "parentToolUseId"
        )
        if parent_tool_use_id is not None:
            child_activity.append((index, parent_tool_use_id))
        for block in message_tool_blocks(message):
            if block.parent_tool_use_id is not None:
                child_activity.append((index, block.parent_tool_use_id))
            if block.block_type == "tool_use" and block.tool_name == "SendMessage":
                target = _send_message_target(block)
                if target is not None:
                    send_messages.append((index, block.tool_use_id, target))
        if is_task_notification_message(message):
            notices.extend(
                (index, event)
                for event in task_events_from_notification_text(
                    message_text(message),
                    timestamp_ms=_message_timestamp_ms(message),
                )
            )

    # A directly-addressed Agent notice is also a valid task-id join when an
    # older/sidechain receipt did not carry an agentId. It must agree with any
    # receipt identity already present, otherwise the mapping is ambiguous.
    for _, event in notices:
        if event.tool_use_id is None:
            continue
        call = calls.get(event.tool_use_id)
        if call is None or call.block.tool_name != "Agent":
            continue
        receipt_task_id = _agent_task_id_from_receipt(call)
        if receipt_task_id is not None and receipt_task_id != event.task_id:
            logger.warning(
                "Claude history Agent task link conflicts with receipt "
                "tool_use_id={} notice_task_id={} receipt_task_id={}",
                event.tool_use_id,
                event.task_id,
                receipt_task_id,
            )
            continue
        task_roots.setdefault(event.task_id, set()).add(event.tool_use_id)

    # Map each SendMessage alias to its single unambiguous original Agent card.
    send_aliases: dict[str, set[str]] = {}
    for _, send_tool_use_id, task_id in send_messages:
        roots = task_roots.get(task_id, set())
        if len(roots) == 1:
            send_aliases.setdefault(task_id, set()).add(send_tool_use_id)

    task_activity: dict[str, list[int]] = {}
    for index, send_tool_use_id, task_id in send_messages:
        roots = task_roots.get(task_id, set())
        if len(roots) == 1 and send_tool_use_id in send_aliases.get(task_id, set()):
            task_activity.setdefault(task_id, []).append(index)

    # Activity rows from a resumed child can name either the original Agent
    # tool id or the SendMessage alias. Only unambiguous aliases count.
    tool_id_tasks: dict[str, set[str]] = {}
    for task_id, roots in task_roots.items():
        if len(roots) == 1:
            root_id = next(iter(roots))
            tool_id_tasks.setdefault(root_id, set()).add(task_id)
            for alias in send_aliases.get(task_id, set()):
                tool_id_tasks.setdefault(alias, set()).add(task_id)
    for index, parent_tool_use_id in child_activity:
        for task_id in tool_id_tasks.get(parent_tool_use_id, set()):
            task_activity.setdefault(task_id, []).append(index)

    terminal_events: dict[str, list[tuple[int, ClaudeTaskEvent]]] = {}
    for index, event in notices:
        task_id = event.task_id
        roots = task_roots.get(task_id, set())
        if len(roots) != 1:
            logger.debug(
                "Claude history notification has no unique Agent task link "
                "task_id={} roots={}",
                task_id,
                sorted(roots),
            )
            continue
        root_id = next(iter(roots))
        if event.tool_use_id is not None:
            pointed_call = calls.get(event.tool_use_id)
            # A tool id that resolves on the visible chain is a second address
            # to cross-check; one that does not (trimmed or sidechain calls,
            # other providers' id shapes) carries no addressable target and is
            # treated like a notice without a tool id — the task-id lineage
            # above is the join that folds it.
            if pointed_call is not None:
                if pointed_call.block.tool_name == "Agent":
                    if event.tool_use_id != root_id:
                        continue
                    receipt_task_id = _agent_task_id_from_receipt(pointed_call)
                    if receipt_task_id is not None and receipt_task_id != task_id:
                        continue
                elif pointed_call.block.tool_name == "SendMessage":
                    target = _send_message_target(pointed_call.block)
                    if target != task_id or event.tool_use_id not in send_aliases.get(task_id, set()):
                        continue
                else:
                    # A known Bash or other tool notification must never close an Agent.
                    continue
        terminal_events.setdefault(task_id, []).append((index, event))

    # For each task id, the last transcript signal wins: a later SendMessage
    # or child row reopens the task; a later terminal notice closes it again.
    latest_by_task: dict[str, tuple[int, ClaudeTaskEvent | None]] = {}
    for task_id, events in terminal_events.items():
        latest_by_task[task_id] = max(events, key=lambda item: item[0])
    for task_id, indices in task_activity.items():
        latest_activity = max(indices)
        terminal = latest_by_task.get(task_id)
        if terminal is None or latest_activity > terminal[0]:
            latest_by_task[task_id] = (latest_activity, None)

    states_by_root: dict[str, list[tuple[int, str, ClaudeTaskEvent | None]]] = {}
    for task_id, (index, event) in latest_by_task.items():
        roots = task_roots.get(task_id, set())
        if len(roots) != 1:
            continue
        root_id = next(iter(roots))
        states_by_root.setdefault(root_id, []).append((index, task_id, event))

    folds: dict[int, list[_AgentTaskNotificationFold]] = {}
    for root_id, states in states_by_root.items():
        call = root_calls.get(root_id)
        if call is None:
            continue
        overlay = ClaudeAgentTaskOverlay()
        statuses: list[tuple[int, str | None]] = []
        if scan_history and root_id in scan_root_ids:
            # A root this window only knows through the raw transcript was
            # dispatched before a compaction (or in a previous process): the
            # window's own notices cannot carry the card's accumulated
            # summary/usage. Merge the scan's earlier notices underneath; a
            # notice newer than the window's own state is not applied, so the
            # status and the fields it owns stay the window's word.
            for _, task_id, state_event in states:
                ceiling = state_event.end_time if state_event is not None else None
                for _, history_event in scan_history.get(task_id, ()):
                    if (
                        ceiling is not None
                        and history_event.end_time is not None
                        and history_event.end_time > ceiling
                    ):
                        continue
                    history_part, _ = agent_task_overlay_for_event(history_event)
                    overlay.merge(history_part)
        for index, task_id, event in sorted(states, key=lambda item: item[0]):
            normalized = event or ClaudeTaskEvent(
                kind="progress",
                task_id=task_id,
                status="running",
            )
            part, status = agent_task_overlay_for_event(normalized)
            overlay.merge(part)
            statuses.append((index, status))
        status = (
            "running"
            if any(state is None for _, _, state in states)
            else max(statuses, key=lambda item: item[0])[1]
        )
        if status in AGENT_CARD_TERMINAL_STATUSES:
            # The wire's single total is the last call's context, not what the
            # run consumed; the task's transcript keeps every call's usage and
            # is final now, so the fold publishes the real 输入/输出 split.
            totals: dict[str, int] = {}
            for _, task_id, _ in states:
                usage = subagent_token_usage(
                    cwd=session.cwd,
                    external_session_id=session.external_session_id,
                    task_id=task_id,
                    force=True,
                )
                for key, value in (usage or {}).items():
                    totals[key] = totals.get(key, 0) + value
            if totals:
                overlay.usage.update(totals)
        index = max(state_index for state_index, _, _ in states)
        folds.setdefault(index, []).append(
            _AgentTaskNotificationFold(
                tool_use_id=root_id,
                overlay=overlay,
                status=status,
                base=synthesized_agent_call_content(session, call),
                turn_id=call.turn_id,
            )
        )
    return folds


def _raw_transcript_path(session: ClaudeSession) -> Path | None:
    if not session.cwd or not session.external_session_id:
        return None
    return (
        claude_projects_dir()
        / claude_project_key(session.cwd)
        / f"{session.external_session_id}.jsonl"
    )


def _read_raw_transcript_scan(session: ClaudeSession) -> RawTranscriptScan | None:
    """Scan this session's raw transcript JSONL, or ``None`` when unreadable.

    The SDK message view drops some persisted rows (R1); the raw file is where
    the dropped terminal notices — and the only launch timestamps (F5) —
    survive. The scan is cached by (path, size, mtime, prefix) so the settle
    sync's repeated reads of an unchanged file cost one dict lookup (F8).

    This synchronous form stays for tests and non-async callers. Production
    async paths use :func:`_read_raw_transcript_scan_async`, which runs the
    same scan on the bounded scan service instead of the event loop.
    """

    path = _raw_transcript_path(session)
    if path is None:
        return None
    try:
        return scan_transcript_file(path)
    except Exception:  # noqa: BLE001
        logger.exception(
            "Claude raw transcript read failed external_session_id={}",
            session.external_session_id,
        )
        return None


async def _read_raw_transcript_scan_async(
    session: ClaudeSession,
    *,
    priority: Priority = "foreground",
) -> RawTranscriptScan | None:
    """Async seam: scan off the event loop with single-flight/cancellation."""

    path = _raw_transcript_path(session)
    if path is None:
        return None
    try:
        return await get_scan_service().scan(path, priority=priority)
    except Exception:  # noqa: BLE001
        logger.exception(
            "Claude raw transcript read failed external_session_id={}",
            session.external_session_id,
        )
        return None


def _raw_history_notices(
    messages: tuple[Any, ...],
    scan: RawTranscriptScan | None,
    *,
    window_origin_uuid: str | None = None,
) -> tuple[tuple[int, ClaudeTaskEvent], ...]:
    """Raw-only terminal notices the SDK view dropped, placed at their anchor.

    Empty ``scan`` (no raw transcript) means no raw notices — the fold then
    behaves exactly as before. A notice participates only when its raw-file
    anchor resolves inside this window (see ``raw_only_notices``); it is folded
    at the anchor's index so the window's own later signals still win.

    ``window_origin_uuid`` is the incremental cursor's last-message uuid, when
    this projection is an incremental pass (D-B): the raw-only notices the
    window cut off are admitted past it. A rebase / first sync / full snapshot
    passes ``None`` and keeps the old gate exactly.
    """

    if scan is None or not scan.notices:
        return ()
    sdk_uuid_order: dict[str, int] = {}
    for index, message in enumerate(messages):
        # Each notice's anchor is the raw transcript row's `uuid`. The SDK
        # message view exposes that uuid under `.uuid`, while `message_id`
        # prefers the nested Anthropic `message.id` — a *different* string on
        # assistant rows. Key BOTH id spaces, or every notice anchored on an
        # assistant row silently drops out of the fold (red-team P0: keying
        # `message_id` alone placed 0 of 41 real notices).
        for key in (message_id(message), getattr(message, "uuid", None)):
            if isinstance(key, str) and key and key not in sdk_uuid_order:
                sdk_uuid_order[key] = index
    try:
        return raw_only_notices(
            scan,
            sdk_uuid_order=sdk_uuid_order,
            window_origin_uuid=window_origin_uuid,
        )
    except Exception:  # noqa: BLE001
        logger.exception("Claude raw transcript notification scan failed")
        return ()


def _send_message_target(block: ClaudeToolBlock) -> str | None:
    tool_input = block.tool_input
    if not isinstance(tool_input, Mapping):
        return None
    target = tool_input.get("to")
    return target if isinstance(target, str) and target else None


def _agent_task_id_from_receipt(call: ClaudePendingToolCall) -> str | None:
    receipt = call.result_block
    if receipt is None or receipt.block_type != "tool_result":
        return None
    return receipt_agent_id(receipt.tool_result_metadata, None)


def _message_timestamp_ms(message: Any) -> int | None:
    """The transcript message's wall-clock time in epoch milliseconds.

    The SDK's top-level ``SessionMessage`` exposes no timestamp today (its
    conversion drops the transcript's ISO field; verified on 0.2.162/0.2.163),
    so this stays attribute-first: fixtures and any future SDK that carry it
    give the fold its ``endTime``; without one the fold omits it, exactly like
    the live notification frame, which carries no end time either.
    """

    value = _attr(message, "timestamp")
    if isinstance(value, bool):
        return None
    if isinstance(value, int | float):
        return int(value)
    if isinstance(value, str):
        try:
            # Python 3.11+ parses the transcript's trailing "Z" natively.
            parsed = datetime.fromisoformat(value)
        except ValueError:
            return None
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=UTC)
        return int(parsed.timestamp() * 1000)
    return None


def _without_maintenance_messages(messages: tuple[Any, ...]) -> tuple[Any, ...]:
    """Hide the internal CronList exchange when rebuilding a native transcript.

    The marker is the exact prompt persisted by Claude, so it also works after
    a connector restart without relying on in-memory response flags.
    """
    visible: list[Any] = []
    maintenance = False
    for message in messages:
        role = message_role(message)
        text = message_text(message)
        blocks = message_tool_blocks(message)
        if role == "user" and text is not None and text.strip() in {
            RECONCILE_PROMPT,
            LEGACY_RECONCILE_PROMPT,
        }:
            maintenance = True
            continue
        if maintenance:
            # A real user prompt or a native scheduled-task notification starts
            # a new turn. Tool results from CronList are not user prompts.
            if is_synthetic_control_message(message) or (
                role == "user" and text and not blocks
            ):
                maintenance = False
            elif role == "assistant" and not any(
                block.block_type == "tool_use" for block in blocks
            ):
                # Without the marker this may be a new scheduled reply, even
                # if the maintenance call had no visible final answer.
                maintenance = False
                if text is not None and text.strip() == RECONCILE_DONE_MARKER:
                    continue
            else:
                continue
        visible.append(message)
    return tuple(visible)


def _history_tool_call_context(
    session: ClaudeSession,
    messages: tuple[Any, ...],
    *,
    turn_ids: Mapping[str, str] | None = None,
) -> tuple[dict[str, ClaudePendingToolCall], frozenset[str]]:
    calls: dict[str, ClaudePendingToolCall] = {}
    result_blocks: dict[str, ClaudeToolBlock] = {}
    hidden_tool_use_ids: set[str] = set()
    if turn_ids is None:
        # No chain-level mapping (raw-row rebuilds): derive the same ids from
        # the rows given, which is exactly the pre-v6 behaviour for a full
        # chain and a best-effort seed for a detached fragment.
        turn_ids = _history_turn_ids(messages, None)
    for message in messages:
        role = message_role(message)
        turn_id = turn_ids.get(_history_turn_key(message)) or _history_turn_id(
            _history_user_turn_seed(message) or "initial"
        )
        # Carried onto the call block so a rebase from this lookup (a window
        # whose tool_use frame falls outside it) rebuilds the same tool rows
        # the full import minted — usage included — instead of stripping it.
        # Enriched exactly like the live tool rows, so a history rebuild and
        # the live projection publish one shape.
        usage = (
            enrich_usage(
                message_usage(message),
                model=message_model(message),
                probe=session.context_probe,
            )
            if role == "assistant"
            else None
        )
        for block in message_tool_blocks(message):
            if block.block_type == "tool_result":
                result_blocks[block.tool_use_id] = block
                continue
            if block.block_type != "tool_use":
                continue
            if is_hidden_tool_name(block.tool_name):
                hidden_tool_use_ids.add(block.tool_use_id)
                continue
            calls[block.tool_use_id] = ClaudePendingToolCall(
                block=(
                    replace(block, usage=usage)
                    if usage is not None
                    else block
                ),
                turn_id=turn_id,
            )
    for tool_use_id, result_block in result_blocks.items():
        pending = calls.get(tool_use_id)
        if pending is not None:
            calls[tool_use_id] = replace(pending, result_block=result_block)
    return calls, frozenset(hidden_tool_use_ids)


async def _match_history_client_messages(
    *,
    session: ClaudeSession,
    messages: tuple[Any, ...],
    pending_messages: ClaudePendingClientMessageRegistry | None,
    prefer_latest: bool = True,
) -> dict[str, ClaudeClientMessageBinding]:
    if pending_messages is None or session.external_session_id is None:
        return {}
    user_messages = await asyncer.asyncify(_history_user_messages)(messages)
    return pending_messages.match_history_messages(
        session_id=session.session_id,
        external_session_id=session.external_session_id,
        messages=user_messages,
        prefer_latest=prefer_latest,
    )


def _history_user_messages(
    messages: tuple[Any, ...],
) -> tuple[ClaudeHistoryUserMessage, ...]:
    return tuple(
        ClaudeHistoryUserMessage(native_message_id=native_id, text=text)
        for message in messages
        for role in (message_role(message),)
        for native_id in (message_id(message),)
        for text in (message_text(message),)
        if (
            role == "user"
            and native_id is not None
            and text is not None
            and not is_synthetic_control_message(message)
        )
    )


def _resequence_history_items(
    items: tuple[RuntimeTimelineItem, ...],
) -> tuple[RuntimeTimelineItem, ...]:
    return tuple(replace(item, order_seq=index) for index, item in enumerate(items, 1))


def _dedupe_history_items(
    items: list[RuntimeTimelineItem],
) -> tuple[RuntimeTimelineItem, ...]:
    deduped: list[RuntimeTimelineItem] = []
    index_by_id: dict[str, int] = {}
    for item in items:
        existing_index = index_by_id.get(item.id)
        if existing_index is None:
            index_by_id[item.id] = len(deduped)
            deduped.append(item)
            continue
        deduped[existing_index] = _merge_duplicate_history_item(
            deduped[existing_index],
            item,
        )
    return tuple(deduped)


def _merge_duplicate_history_item(
    existing: RuntimeTimelineItem,
    incoming: RuntimeTimelineItem,
) -> RuntimeTimelineItem:
    if existing.type != "tool" or incoming.type != "tool":
        return incoming

    content = {**existing.content, **incoming.content}
    return replace(
        incoming,
        order_seq=existing.order_seq,
        content=content,
        content_hash=timeline_content_hash(
            item_type=incoming.type,  # type: ignore[arg-type]
            status=incoming.status,  # type: ignore[arg-type]
            role=incoming.role,  # type: ignore[arg-type]
            content=content,
        ),
    )


def _history_seam_for_page_one(
    merged_page: tuple[SessionMeta, ...],
    *,
    local_sessions: tuple[SessionMeta, ...],
) -> int:
    """How many history sessions page 1 actually exposed (R1 P2-6).

    Page 1 is `(_merge(local, history))[:limit]`, and the merge sorts by
    ordering time, so the history entries that survived truncation are the
    first N of the history list. Every local-only session in the page pushes
    one history entry off the end, and those displaced entries are in no
    rotation window either — the sweep would step over them at every page
    boundary. The ladder therefore starts at the seam (the first index page 1
    did not expose) rather than at a fixed page multiple.

    An entry counts as history-derived when no local session carries its id:
    a session present in both was merged into one entry, which page 1
    already covers under its local identity, so counting it as covered is
    the conservative choice (the ladder may re-read it; it may not skip it).
    """

    if not local_sessions:
        return len(merged_page)
    local_ids = {
        identifier
        for session in local_sessions
        for identifier in (session.session_id, session.external_session_id)
        if identifier
    }
    return sum(
        1
        for session in merged_page
        if session.session_id not in local_ids
        and (
            session.external_session_id is None
            or session.external_session_id not in local_ids
        )
    )


def _page_one_covers_library(
    *,
    merged_page: tuple[SessionMeta, ...],
    history_page: SessionListPage,
    history_sessions: tuple[SessionMeta, ...],
    limit: int,
) -> bool:
    """Whether page 1 provably covers the entire library (T1b).

    The rotation ladder walks window after window until a read proves where
    the library ends. A library whose whole list fits inside the first page
    can never prove that from a window — every window past the seam is
    legitimately empty, and an empty window is not proof (R1 P1-2/P1-3) — so
    the sweep would read one empty window per cycle forever. The page that
    DOES cover such a library says so instead, on three conditions that
    together make the claim sound:

    * the history read succeeded (`read_failed` is False);
    * the SDK returned fewer rows than the page size, so this read reached
      the end of the list rather than a page boundary (a full window is
      unprovable either way: the library may be exactly one page, or longer
      — the residual the ladder still has to walk);
    * every row the read returned was keyed (a row without an id cannot be
      found on the page either) and every session this page would have
      compared is on the merged page, claimed by session id or external id
      — so a session merged with its local overlay counts as covered.

    The checked list is the FILTERED history list. Sessions the live/active
    filters dropped are excluded on purpose: a paged window applies the same
    filters, so the sweep could never rebuild them either, and their own
    sync paths (or page 1, once they settle) own them. Any session that was
    displaced off the merged page is still checked — none of the conditions
    above may be skipped, so the flag stays False exactly when the ladder
    still has something to walk.
    """

    if history_page.read_failed:
        return False
    if history_page.history_scanned >= limit:
        # The SDK filled the window: a full page is a page boundary, not the
        # end of the library.
        return False
    if len(history_page) != history_page.history_scanned:
        # Rows the reader could not key on are rows it cannot vouch for.
        return False
    covered = {
        identifier
        for session in merged_page
        for identifier in (session.session_id, session.external_session_id)
        if identifier
    }
    return all(
        session.session_id in covered
        or (
            session.external_session_id is not None
            and session.external_session_id in covered
        )
        for session in history_sessions
    )


def _merge_session_metas(
    local_sessions: tuple[SessionMeta, ...],
    history_sessions: tuple[SessionMeta, ...],
) -> tuple[SessionMeta, ...]:
    merged: list[SessionMeta] = []
    index_by_session_id: dict[str, int] = {}
    index_by_external_id: dict[str, int] = {}
    for session in (*local_sessions, *history_sessions):
        existing_index = index_by_session_id.get(session.session_id)
        if existing_index is None and session.external_session_id is not None:
            existing_index = index_by_external_id.get(session.external_session_id)
        if existing_index is not None:
            merged[existing_index] = _merge_session_meta(
                merged[existing_index],
                session,
            )
            continue

        index_by_session_id[session.session_id] = len(merged)
        if session.external_session_id is not None:
            index_by_external_id[session.external_session_id] = len(merged)
        merged.append(session)
    return tuple(
        sorted(
            merged,
            key=lambda item: item.ordering_time or "",
            reverse=True,
        )
    )


def _filter_history_sessions_for_unresolved_live_sessions(
    *,
    runtime_sessions: tuple[ClaudeSession, ...],
    local_sessions: tuple[SessionMeta, ...],
    history_sessions: tuple[SessionMeta, ...],
) -> tuple[SessionMeta, ...]:
    barriers = _unresolved_live_session_barriers(runtime_sessions)
    if not barriers:
        return history_sessions

    local_session_ids = {session.session_id for session in local_sessions}
    local_external_session_ids = {
        session.external_session_id
        for session in local_sessions
        if session.external_session_id is not None
    }
    filtered: list[SessionMeta] = []
    for session in history_sessions:
        if _session_meta_source(session) != "claude.session/list":
            filtered.append(session)
            continue
        if session.session_id in local_session_ids:
            filtered.append(session)
            continue
        if (
            session.external_session_id is not None
            and session.external_session_id in local_external_session_ids
        ):
            filtered.append(session)

    return tuple(filtered)


def _filter_history_sessions_for_active_local_sessions(
    *,
    runtime_sessions: tuple[ClaudeSession, ...],
    history_sessions: tuple[SessionMeta, ...],
) -> tuple[SessionMeta, ...]:
    active_session_ids = {
        session.session_id
        for session in runtime_sessions
        if session.execution is not None
    }
    active_external_session_ids = {
        session.external_session_id
        for session in runtime_sessions
        if session.execution is not None and session.external_session_id is not None
    }
    if not active_session_ids and not active_external_session_ids:
        return history_sessions
    return tuple(
        session
        for session in history_sessions
        if session.session_id not in active_session_ids
        and session.external_session_id not in active_external_session_ids
    )


def _unresolved_live_session_barriers(
    sessions: tuple[ClaudeSession, ...],
) -> tuple[str, ...]:
    now = time.monotonic()
    barriers: list[str] = []
    for session in sessions:
        if session.external_session_id is not None:
            continue
        if session.execution is None:
            continue
        started_at = session.active_turn_started_at_monotonic
        if started_at is None:
            continue
        age = now - started_at
        if age > UNRESOLVED_LIVE_HISTORY_IMPORT_TTL_SECONDS:
            continue
        barriers.append(session.session_id)
    return tuple(barriers)


def _session_meta_source(session: SessionMeta) -> str:
    source = session.metadata.get("source")
    return str(source) if source is not None else "-"


def _merge_session_meta(primary: SessionMeta, secondary: SessionMeta) -> SessionMeta:
    metadata = dict(primary.metadata)
    secondary_metadata = dict(secondary.metadata)
    primary_sync = metadata.get("sync")
    secondary_sync = secondary_metadata.get("sync")
    if isinstance(primary_sync, Mapping) and isinstance(secondary_sync, Mapping):
        metadata["sync"] = {
            **primary_sync,
            "sources": _sync_sources(primary, secondary),
            "history": dict(secondary_sync)
            if secondary.metadata.get("source") == "claude.session/list"
            else primary_sync.get("history"),
            "requires_timeline_sync": (
                primary_sync.get("requires_timeline_sync") is True
                or secondary_sync.get("requires_timeline_sync") is True
            ),
            "changed": (
                primary_sync.get("changed") is True
                or secondary_sync.get("changed") is True
            ),
            # The local overlay never carries this flag; the history side does.
            # It must survive the merge exactly like the two above, or a session
            # that is both live and history-backed would hide its outdated
            # projection from the library sweep.
            "projection_outdated": (
                primary_sync.get("projection_outdated") is True
                or secondary_sync.get("projection_outdated") is True
            ),
            # The history read is the only side that knows this flag, so a
            # local overlay adopted for a history-only session (D-A,
            # zombie-agent-card §9) must carry it through the merge rather
            # than drop it — otherwise creating a store entry for such a
            # session hides the cursor state the marker predicates read.
            "history_cursor_missing": (
                secondary_sync.get("history_cursor_missing")
                if secondary.metadata.get("source") == "claude.session/list"
                else primary_sync.get("history_cursor_missing")
            ),
        }
    return SessionMeta(
        session_id=primary.session_id,
        external_session_id=primary.external_session_id
        or secondary.external_session_id,
        runtime=primary.runtime,
        title=primary.title or secondary.title,
        cwd=primary.cwd or secondary.cwd,
        ordering_time=max(
            primary.ordering_time or "",
            secondary.ordering_time or "",
        )
        or None,
        metadata=metadata,
    )


def _sync_sources(primary: SessionMeta, secondary: SessionMeta) -> tuple[str, ...]:
    sources: list[str] = []
    for session in (primary, secondary):
        source = session.metadata.get("source")
        if isinstance(source, str) and source not in sources:
            sources.append(source)
    return tuple(sources)


def _session_sync_key(external_session_id: str) -> str:
    return f"claude/session-sync/{external_session_id}"


def _cursor_offset(cursor: str | None) -> int:
    if cursor is None:
        return 0
    try:
        offset = int(cursor)
    except ValueError:
        return 0
    return max(offset, 0)


def _session_title(session: Any) -> str | None:
    # Claude SDK-created sessions may update `summary` to the latest user
    # prompt after every turn. `first_prompt` is the stable fallback title;
    # `custom_title` also contains persisted Claude Code AI titles when present.
    # A compaction restarts the chain from a summary prompt, so skip a
    # candidate that only carries that continuation text instead of showing it.
    for name in ("custom_title", "first_prompt", "summary", "title"):
        value = _string_attr(session, name)
        if value is not None and not is_compact_summary_text(value):
            return value
    return None


def _sync_marker(session: Any) -> str:
    payload = {
        "lastModified": _int_attr(session, "last_modified", "mtime", "updated_at"),
        "fileSize": _int_attr(session, "file_size"),
    }
    encoded = json.dumps(
        payload,
        ensure_ascii=False,
        sort_keys=True,
        separators=(",", ":"),
    )
    return "sha256:" + hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def _sdk_session_metadata(session: Any) -> dict[str, Any]:
    if session is None:
        return {}
    metadata: dict[str, Any] = {}
    for key in (
        "last_modified",
        "file_size",
        "created_at",
        "git_branch",
        "tag",
    ):
        value = _attr(session, key)
        if value is not None:
            metadata[key] = value
    return metadata


def _history_turn_id(turn_seed: str) -> str:
    """The one turn-id format both the live turn and history projection use.

    The input is the transcript-stable seed ALONE — the prompt's row uuid, the
    first assistant message id of a user-less turn, or a raw-walk seed. Nothing
    about the projection context may enter this hash: one native session is
    reachable under two AA aliases (the platform session ``sess_<random>`` and
    the discovery session ``sess_claude_<hash>``), the Server resolves a
    discovery sync into the platform session by external id, and a hash that
    included the alias flipped every row whenever the two writers alternated.
    Measured on 2026-11-22: one connector restart re-keyed 56 sessions /
    27,052 rows, and one turn kept two ids, splitting its step group. The
    primary seeds are uuids (prompt uuid, transcript row uuid, API message
    id); the rare fallbacks (``initial`` / ``turn-index:N`` / ``scheduled:L``)
    are not unique across sessions, which is harmless because grouping is per
    session, the Server treats the id as opaque, and item ids keep their own
    scope.
    """

    digest = hashlib.sha256(turn_seed.encode()).hexdigest()[:24]
    return f"turn_claude_{digest}"


def _history_turn_key(message: Any) -> str:
    """The key a message is looked up by in a turn-id mapping.

    The transcript row uuid is the identity the CLI persists and replays;
    ``message_id`` prefers the Anthropic ``message.id`` on assistant rows
    (shared by every row of one API message), so both id spaces are kept
    apart rather than compared.
    """

    if isinstance(message, Mapping):
        # Raw transcript rows (the post-compact dispatch rebuild) carry their
        # row uuid here; keying them the same as the SDK view's messages lets
        # a fold reuse the turn id the full-chain mapping assigned.
        raw_uuid = message.get("uuid")
        if isinstance(raw_uuid, str) and raw_uuid:
            return f"uuid:{raw_uuid}"
    uuid = getattr(message, "uuid", None)
    if isinstance(uuid, str) and uuid:
        return f"uuid:{uuid}"
    native_id = message_id(message)
    if isinstance(native_id, str) and native_id:
        return f"id:{native_id}"
    return f"obj:{id(message)}"


def _history_user_turn_seed(message: Any) -> str | None:
    """A real user prompt's turn seed: its own transcript row uuid.

    The live connector pre-assigns the wire prompt uuid and the SDK replays
    it as this row's uuid (verified against a real 2.1.285 transcript,
    2026-10-28), so this is the same string the live turn hashed.
    """

    uuid = getattr(message, "uuid", None)
    if isinstance(uuid, str) and uuid:
        return uuid
    return message_id(message)


def _history_assistant_turn_anchor(message: Any) -> str | None:
    """A scheduled (user-less) turn's anchor: its first assistant message id.

    ``message_id`` prefers the Anthropic ``message.id``, which the live
    ``message_start`` frame carries as ``event.message.id`` before any
    partial block is published. One API message may be persisted as several
    rows (thinking / tool_use / text) that all share it. The row uuid is the
    fallback for a provider that omits the API id.
    """

    native_id = message_id(message)
    if isinstance(native_id, str) and native_id:
        return native_id
    uuid = getattr(message, "uuid", None)
    if isinstance(uuid, str) and uuid:
        return uuid
    return None


def _history_turn_ids(
    messages: tuple[Any, ...],
    scan: RawTranscriptScan | None,
) -> dict[str, str]:
    """Assign every message in ``messages`` the turn id its projection carries.

    The walk is deliberately blind to the AA session: the seed of a turn is
    transcript-stable, and the same transcript is projected under two session
    aliases (platform + discovery). Taking no session here makes an
    alias-dependent id impossible to reintroduce at the walk level.

    Computed over the chain the caller passes. The sync path passes the FULL
    visible chain even when it projects only an incremental window, because a
    window that starts mid-turn would otherwise re-derive a fresh seed and
    re-key rows that were already published (v6 requirement: a turn's id may
    not change across windows).

    A scheduled (user-less) turn starts at the hidden prompt row the CLI
    persisted for a fired task (``scan.injected_prompt_rows``), and its seed
    is the FIRST assistant message after that row. That is exactly the frame
    the live reader mints the turn on (``message_start`` carries the same
    ``message.id``), so both paths hash the same anchor.

    A background-task wake-up has the same shape: its ``<task-notification>``
    row is chrome, but it still opens a turn, and the first assistant message
    after it is the anchor both sides hash.
    """

    boundary_lines = (
        sorted(set(scan.injected_prompt_rows.values())) if scan is not None else []
    )
    line_index = scan.uuid_line_index if scan is not None else {}
    turn_ids: dict[str, str] = {}
    turn_seed: str | None = None
    turn_index = 0
    pending_scheduled = False
    boundary_position = 0
    for message in messages:
        uuid = getattr(message, "uuid", None)
        line = (
            line_index.get(uuid)
            if isinstance(uuid, str) and uuid and line_index
            else None
        )
        if line is not None:
            while (
                boundary_position < len(boundary_lines)
                and boundary_lines[boundary_position] <= line
            ):
                pending_scheduled = True
                boundary_position += 1
        role = message_role(message)
        text = message_text(message)
        synthetic_control = is_synthetic_control_message(message)
        if is_task_notification_message(message):
            # A background-task wake-up opens a scheduled turn of its own. The
            # CLI persists it as an ordinary user row carrying text, but it is
            # chrome, and the live reader casts the turn on the first assistant
            # ``message_start``. Without this boundary the wake-up rows keep
            # the previous user turn's seed, and the turn-end sync re-keys them
            # to it (pp 2026-11-16, b1278 10:05:55: five rows, the client split
            # and merged a step group, the page jumped 46 pt).
            pending_scheduled = True
        elif role == "user" and text and not synthetic_control:
            turn_index += 1
            turn_seed = _history_user_turn_seed(message) or f"turn-index:{turn_index}"
            pending_scheduled = False
        elif pending_scheduled and role == "assistant":
            turn_seed = _history_assistant_turn_anchor(message) or (
                f"scheduled:{line}"
            )
            pending_scheduled = False
        if turn_seed is None:
            turn_seed = _history_user_turn_seed(message) or "initial"
        turn_ids[_history_turn_key(message)] = _history_turn_id(turn_seed)
    return turn_ids


#: Stop reasons that mean the assistant is waiting for something and the turn
#: is still moving. Any other non-empty reason is terminal: the wire vocabulary
#: differs across providers/routers (``end_turn``/``stop``/``max_tokens``), and
#: blacklisting the known open ones is safer than whitelisting one provider's
#: terminal spelling. A missing reason (a streaming/partial row) is open too.
_OPEN_ASSISTANT_STOP_REASONS = frozenset(
    {"tool_use", "pause_turn", "tool_calls", "function_call"}
)


def _assistant_stop_reason(message: Any) -> str | None:
    """The API stop reason on either message shape the reader sees.

    The transcript reader returns ``SessionMessage`` objects whose payload is
    the raw API message dict (``message.stop_reason``); the live SDK's
    ``AssistantMessage`` carries the field directly. Reading only the
    attribute silently made every real history turn look unfinished.
    """

    inner = getattr(message, "message", None)
    if isinstance(inner, Mapping):
        value = inner.get("stop_reason")
        if isinstance(value, str):
            return value
    value = getattr(message, "stop_reason", None)
    return value if isinstance(value, str) else None


def turn_completion(
    messages: Sequence[Any],
    turn_ids: Mapping[str, str],
    ended_turn_ids: set[str] | frozenset[str] = frozenset(),
) -> tuple[str | None, str | None]:
    """Return ``(last completed turn id, last visible turn id)``.

    ``completed`` is the newest turn whose final assistant response carries a
    terminal ``stop_reason``; a turn ending in ``tool_use``/``pause_turn`` or a
    user prompt with no reply leaves the previous turn as the last completed
    one. A turn the CLI itself marked stopped (``ended_turn_ids``, the
    ``[Request interrupted by user]`` marker) is ended even when its final
    assistant reason is still open: the user's stop is the terminal fact, and
    the partial reply is exactly what the footer must let them copy.

    ``visible`` is the turn of the last projected message, so the caller can
    tell whether that completed turn is the transcript's last turn or an
    earlier one (the sync must not declare a *different*, still-open turn
    ended by publishing its live id).
    """

    order: list[str] = []
    final_stop_reason: dict[str, str | None] = {}
    visible: str | None = None
    for message in messages:
        turn_id = turn_ids.get(_history_turn_key(message))
        if turn_id is not None:
            visible = turn_id
            if turn_id not in final_stop_reason:
                order.append(turn_id)
                final_stop_reason[turn_id] = None
        if message_role(message) != "assistant" or turn_id is None:
            continue
        # The turn's *final* assistant decides; an intermediate end_turn
        # followed by a tool_use in the same turn still leaves the turn open.
        final_stop_reason[turn_id] = _assistant_stop_reason(message)
    completed: str | None = None
    for turn_id in reversed(order):
        reason = final_stop_reason.get(turn_id)
        if (reason and reason not in _OPEN_ASSISTANT_STOP_REASONS) or (
            turn_id in ended_turn_ids
        ):
            completed = turn_id
            break
    return completed, visible


def turn_has_assistant_reply(
    messages: Sequence[Any],
    turn_ids: Mapping[str, str],
    turn_id: str,
) -> bool:
    """Whether ``turn_id`` produced any assistant row in this chain.

    Used by the sync's conservative fallback: a completed earlier turn may be
    published when the last visible turn is only a dangling user prompt, but
    never when it holds an assistant reply that has not been declared ended.
    """

    return any(
        message_role(message) == "assistant"
        and turn_ids.get(_history_turn_key(message)) == turn_id
        for message in messages
    )


def interrupted_turn_ids_from_messages(
    messages: Sequence[Any],
    turn_ids: Mapping[str, str],
) -> set[str]:
    """The turn ids whose transcript carries the CLI's user-stop marker.

    Computed over the FULL chain, never the sync window: an incremental pass
    can start after the stopped turn and still needs to know its rows are
    already stamped. ``turn_ids`` must be the full-chain mapping for the same
    reason.
    """

    stopped: set[str] = set()
    for message in messages:
        if not is_interrupted_request_message(message):
            continue
        turn_id = turn_ids.get(_history_turn_key(message))
        if turn_id is not None:
            stopped.add(turn_id)
    return stopped


def _timestamp_from_epoch(value: int | None) -> str | None:
    if value is None:
        return None
    seconds = value / 1000 if value > 10_000_000_000 else value
    return datetime.fromtimestamp(seconds, tz=UTC).isoformat().replace("+00:00", "Z")


def _int_attr(item: Any, *names: str) -> int | None:
    for name in names:
        value = _attr(item, name)
        if isinstance(value, bool):
            continue
        if isinstance(value, int):
            return value
        if isinstance(value, str):
            try:
                return int(value)
            except ValueError:
                continue
    return None


def _string_attr(item: Any, *names: str) -> str | None:
    for name in names:
        value = _attr(item, name)
        if isinstance(value, str) and value:
            return value
    return None


def _attr(item: Any, name: str) -> Any:
    if isinstance(item, Mapping):
        return item.get(name)
    return getattr(item, name, None)
