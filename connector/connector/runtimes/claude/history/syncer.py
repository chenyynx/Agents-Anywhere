from __future__ import annotations

import asyncio
from collections.abc import Awaitable, Callable, Mapping
from dataclasses import dataclass, field, replace
from pathlib import Path

import asyncer

from connector.logging import logger
from connector.runtime_protocol import (
    PreparedSessionTimelineSync,
    RuntimeConfig,
    RuntimeTimelineItem,
    RuntimeTimelineSnapshot,
    RuntimeUpstreamError,
)
from connector.runtime_protocol.host import RuntimeHostClient
from connector.runtimes.claude.domain.context_report import (
    ClaudeContextProbe,
)
from connector.runtimes.claude.domain.pending_messages import (
    ClaudePendingClientMessageRegistry,
)
from connector.runtimes.claude.domain.session import ClaudeSession
from connector.runtimes.claude.history.cursor import cursor_for, messages_after_cursor
from connector.runtimes.claude.history.state import ClaudeHistoryCursorStore
from connector.runtimes.claude.sdk.client import SdkLoader, load_sdk
from connector.runtimes.claude.sdk.history import (
    read_sdk_session_info,
    read_sdk_session_messages,
)
from connector.runtimes.claude.sessions.cache import ClaudeSessionStore
from connector.runtimes.claude.sessions.reader import (
    _history_items_from_messages,
    _history_tool_call_context,
    _history_turn_id,
    _history_turn_ids,
    _match_history_client_messages,
    interrupted_turn_ids_from_messages,
    turn_completion,
    turn_has_assistant_reply,
    _raw_transcript_path,
    _read_raw_transcript_scan_async,
    _sdk_session_metadata,
    _session_title,
    _string_attr,
    _timestamp_from_epoch,
    _without_maintenance_messages,
)
from connector.runtimes.claude.sessions.subagent_oracle import ClaudeSubagentOracle
from connector.runtimes.claude.sessions.sync_state import (
    ClaudePendingSessionSync,
    ClaudeSessionSyncStateStore,
)

# The first sync of a session in a process reads the SDK's full transcript
# (parsed in a worker thread). A normal session is well under a second; the cap
# bounds a pathologically large file so the pre-turn gate can never hold a
# user's message indefinitely. A timed-out attempt publishes nothing and marks
# nothing, so the turn-end sync retries the same rebase later.
FIRST_SYNC_TIMEOUT_SECONDS = 15.0


def provisional_anchor_key(session_id: str) -> str:
    """Sync-state key for a provisional scheduled turn's live -> history map."""

    return f"claude/turn-anchor/{session_id}"


def _transcript_signature(path: Path | None) -> tuple[int, int] | None:
    """Cheap growth/mtime proof that a transcript did not move during a read."""

    if path is None:
        return None
    try:
        stat = path.stat()
    except OSError:
        return None
    return stat.st_size, stat.st_mtime_ns


def _live_turn_native_ids(
    session: ClaudeSession | None,
    live_turn_id: str,
) -> list[str]:
    """Native ids of the live turn's first assistant message, in anchor order.

    The history anchor prefers the API message id (``nativeMessageId``) and
    falls back to the row uuid (``nativeItemId``). The live session still holds
    the turn's rows under its provisional id, so this is the bridge between
    the two id spaces when no transcript read is available (connector restart
    before the settle sync) or when the read must be matched to the settled
    turn.
    """

    if session is None:
        return []
    items = [
        item
        for item in session.timeline_items.values()
        if item.turn_id == live_turn_id
    ]
    items.sort(key=lambda item: item.order_seq)
    for item in items:
        if item.type != "message" or item.role != "assistant":
            continue
        values: list[str] = []
        for key in ("nativeMessageId", "nativeItemId"):
            value = item.source.get(key)
            if isinstance(value, str) and value:
                values.append(value)
        return values
    return []


def _live_turn_history_ids(
    session: ClaudeSession | None,
    live_turn_id: str,
) -> set[str]:
    """The transcript turn ids the live turn's rows would anchor on.

    The caller intersects this with the turn ids actually present in the read:
    a non-empty match proves the read includes the settled turn, while an
    empty one means the read predates it and its previous completed turn must
    not be published.
    """

    return {
        _history_turn_id(value)
        for value in _live_turn_native_ids(session, live_turn_id)
    }


def live_turn_history_id(
    session: ClaudeSession | None,
    live_turn_id: str,
) -> str | None:
    """The preferred transcript id for a provisional live turn, if known."""

    values = _live_turn_native_ids(session, live_turn_id)
    return _history_turn_id(values[0]) if values else None


@dataclass(slots=True)
class ClaudeHistorySyncer:
    config: RuntimeConfig
    host: RuntimeHostClient
    session_store: ClaudeSessionStore
    sdk_loader: SdkLoader | None
    cursor_store: ClaudeHistoryCursorStore
    sync_states: ClaudeSessionSyncStateStore
    pending_messages: ClaudePendingClientMessageRegistry
    oracle: ClaudeSubagentOracle | None = None
    #: Tasks the live transport vouches for, per session (F2). See
    #: ``ClaudeSessionReader.live_task_ids``.
    live_task_ids: Callable[[ClaudeSession], frozenset[str]] | None = None
    #: Sessions this process has synced at least once. The first sync of a
    #: session in a process is always a full-chain rebase (see
    #: ``prepare_session_timeline_sync``), so a row the Server never received —
    #: a stuck turn's tail, a crash mid-turn — is backfilled *before* this
    #: process publishes a live row, while the Server still has nothing newer
    #: to append it after. Membership also answers "may the pre-turn gate skip
    #: the sync?".
    synced_sessions: set[str] = field(default_factory=set)
    #: (session id, turn id) -> the item id the live fallback published for
    #: that turn's result-envelope reply. The rebuild re-keys its own final
    #: assistant body to this id so the two writers upsert one row instead of
    #: two (``_publish_result_text``; 2026-11-10). Bounded: only the newest
    #: bindings can still be waiting for their turn's rebuild.
    turn_result_text_items: dict[tuple[str, str], str] = field(default_factory=dict)
    _TURN_RESULT_BINDING_LIMIT = 256

    def has_synced(self, external_session_id: str | None) -> bool:
        """Whether this process already ran a history sync for the session."""

        return (
            external_session_id is not None
            and external_session_id in self.synced_sessions
        )

    def bind_turn_result_text(
        self, *, session_id: str, turn_id: str, item_id: str
    ) -> None:
        """Remember the live fallback row of one turn's result text.

        The rebuild uses it to publish that turn's final assistant body under
        the same item id, carrying the transcript's own native message id
        (``_rekey_turn_result_text``).
        """

        key = (session_id, turn_id)
        self.turn_result_text_items[key] = item_id
        overflow = len(self.turn_result_text_items) - self._TURN_RESULT_BINDING_LIMIT
        if overflow > 0:
            for stale in list(self.turn_result_text_items)[:overflow]:
                del self.turn_result_text_items[stale]

    async def ensure_first_sync(
        self,
        session_id: str,
        external_session_id: str | None,
        *,
        timeout: float | None = FIRST_SYNC_TIMEOUT_SECONDS,
    ) -> None:
        """Run the one full-chain sync this process owes the session, if due.

        Called on the path that is about to publish the session's first live
        row in this process (a user turn, a scheduled wake turn). The pass is a
        rebase by construction, so any hole a previous process left behind is
        backfilled before the Server has a newer row to append it after.

        Best-effort by contract: a failure or timeout is logged and swallowed —
        the live path must never be blocked by history upkeep, and the turn-end
        sync retries the same pass.
        """

        if external_session_id is None or self.has_synced(external_session_id):
            return
        try:
            await asyncio.wait_for(
                self.sync_session_timeline(session_id, external_session_id),
                timeout=timeout,
            )
        except Exception:  # noqa: BLE001
            logger.exception(
                "Claude first history sync failed session_id={} "
                "external_session_id={}",
                session_id,
                external_session_id,
            )

    async def sync_session_timeline(
        self,
        session_id: str,
        external_session_id: str | None,
    ) -> bool:
        prepared = await self.prepare_session_timeline_sync(
            session_id,
            external_session_id,
        )
        if prepared is None:
            return False
        if prepared.snapshot is not None:
            snapshot = prepared.snapshot
            await self.host.timeline_sync(
                session_id=snapshot.session_id,
                runtime=snapshot.runtime,
                external_session_id=snapshot.external_session_id,
                items=snapshot.items,
                complete=snapshot.complete,
                metadata=snapshot.metadata,
            )
        if prepared.commit is not None:
            await prepared.commit()
        return True

    async def prepare_session_timeline_sync(
        self,
        session_id: str,
        external_session_id: str | None,
        base_turn_id: str | None = None,
    ) -> PreparedSessionTimelineSync | None:
        if external_session_id is None:
            snapshot = self.session_store.snapshot(session_id=session_id)
            # The live store is the only source for this session. Its order is
            # the live allocator's (a chain position, not an append), so the
            # batch carries chain authority like every other local snapshot;
            # without it the Server appends unseen rows after the newest one.
            snapshot = replace(
                snapshot,
                metadata={**snapshot.metadata, "windowOrder": True},
            )

            async def commit_local_snapshot() -> None:
                self.session_store.mark_synced(session_id)

            return PreparedSessionTimelineSync(
                snapshot=snapshot,
                commit=commit_local_snapshot,
            )
        pending_session_sync = self.sync_states.pending_for(external_session_id)

        local_session = self.session_store.get(session_id, external_session_id)
        # A transcript write during this read means a turn may have ended after
        # the snapshot was taken. Keep the rows, but never let the stale
        # lastTurnId replace the Server's newer live id.
        transcript_path = None
        if (
            local_session is not None
            and getattr(local_session, "cwd", None)
            and getattr(local_session, "external_session_id", None)
        ):
            transcript_path = _raw_transcript_path(local_session)
        transcript_before = _transcript_signature(transcript_path)
        if local_session is not None and local_session.active_turn_id is not None:
            logger.debug(
                "Claude history sync skipped active session session_id={} external_session_id={}",
                session_id,
                external_session_id,
            )
            return PreparedSessionTimelineSync(snapshot=None)
        if local_session is not None and (
            local_session.timeline_revision > local_session.synced_revision
        ):
            snapshot = self.session_store.snapshot(
                session_id=session_id,
                external_session_id=external_session_id,
            )
            # The live store is re-publishing rows the Server may never have
            # received. Their order is the live allocator's — a real chain
            # position, not an append — so the batch carries the same
            # windowOrder authority a cursor window does. Without it the
            # Server appends every unseen row after the newest one, and a
            # missed old turn lands at the end of the timeline (2026-11-10:
            # an Agent-call message group from 02:21 was re-published at the
            # 03:08 restart and drawn after the newest reply). A healthy retry
            # is a no-op: the plan only positions rows that need one.
            snapshot = replace(
                snapshot,
                metadata={**snapshot.metadata, "windowOrder": True},
            )

            async def commit_local_retry() -> None:
                self.session_store.mark_synced(session_id, external_session_id)

            return PreparedSessionTimelineSync(
                snapshot=snapshot,
                commit=commit_local_retry,
            )

        try:
            info, messages = await self._read_history(external_session_id)
        except Exception as exc:
            logger.exception(
                "Claude history sync failed external_session_id={}",
                external_session_id,
            )
            raise RuntimeUpstreamError(
                f"Claude history sync failed for session {external_session_id}"
            ) from exc

        cursor = cursor_for(info, messages)
        previous_cursor = await self.cursor_store.read(external_session_id)
        # The first sync of a session in this process is a full-chain rebase
        # even when the stored cursor still matches. A cursor only proves where
        # a previous process stopped reading, not that the Server received
        # every row before it: a stuck turn or a crash mid-turn leaves a hole
        # behind a perfectly valid cursor, and the Server can only *append* a
        # hole it learns about later (2026-11-09 incident). The rebase is what
        # lets the Server place those rows by chain order instead.
        forced_rebase = external_session_id not in self.synced_sessions
        if forced_rebase:
            previous_cursor = None
        elif previous_cursor == cursor:
            return PreparedSessionTimelineSync(
                snapshot=None,
                commit=self.session_sync_commit(pending_session_sync),
            )

        # The cursor classifies the window itself. A compaction rewrites the chain
        # and leaves the stored uuid dangling, so it rebases onto the whole
        # transcript, and so does the first sync of a session. Republishing every
        # item is idempotent (stable ids + server-side merge), and matching
        # pending client messages against the latest text keeps send order after a
        # rebuild.
        window = messages_after_cursor(messages, previous_cursor)
        sync_messages = window.messages
        rebased = window.rebased
        if rebased and previous_cursor is not None:
            logger.info(
                "Claude history cursor rebased after chain rewrite "
                "external_session_id={} reason={} previous_uuid={} "
                "previous_count={} count={}",
                external_session_id,
                window.reason,
                previous_cursor.last_message_uuid,
                previous_cursor.message_count,
                len(messages),
            )
        visible_messages = _without_maintenance_messages(messages)
        visible_ids = {id(message) for message in visible_messages}
        sync_messages = tuple(
            message for message in sync_messages if id(message) in visible_ids
        )
        live_session = self.session_store.get(session_id, external_session_id)
        # Steers the runtime queued but has not read yet. The transcript scan
        # runs between the prompt's turn end and the queued steer's own turn,
        # so it sees the message before the live echo does; typing it as a
        # user prompt opened a turn the client never had, and the echo's
        # correction retracted the finished turn's footer (pp 2026-11-23).
        # The copy is a C-level `frozenset` with no await inside, so a steer
        # taken by a concurrently starting turn cannot tear it. The
        # active-execution check above is an entry gate, not a lock: a turn
        # can start during the history read, and then this set is empty. The
        # persisted binding flag still identifies that row (review
        # 2026-11-23).
        steering_native_ids = (
            frozenset(live_session.pending_steers)
            if live_session is not None
            else frozenset()
        )
        session = _history_session(
            session_id,
            external_session_id,
            info,
            context_probe=(
                live_session.context_probe if live_session is not None else None
            ),
        )
        # D-A (zombie-agent-card §9): the evidence sweep iterates the STORE's
        # sessions (``session_store.sessions()``), so a session this connector
        # has only ever read through history — never driven live — must have a
        # store entry or the sweep is blind to it and its stale cards never
        # close. The history read is the one path that knows the cwd and the
        # external id the oracle's probe needs.
        #
        # Adopt the entry only for a session that actually carries an Agent card
        # (see the gated call after ``items`` is computed): the sweep judges
        # cards, so a session with none has nothing to heal, and adopting every
        # history session would balloon the store and perturb the library
        # rotation's page accounting. A value the live transport already
        # authored stays authoritative (the G1 guard): ``ensure`` overwrites a
        # truthy field, so pass None for any value the store already holds.
        raw_scan = await _read_raw_transcript_scan_async(session)
        # Turn identity is computed over the FULL chain even when the
        # projection below only covers an incremental window: a window that
        # starts mid-turn must reproduce the seed the full import used, or the
        # same row would be re-keyed with a different turn id on every sync.
        turn_ids = _history_turn_ids(visible_messages, raw_scan)
        # The last turn whose final assistant response ended, plus the turn of
        # the last projected message. A turn ending in tool_use/pause/None is
        # still open; publishing an older completed id is only safe when the
        # open turn is not the one this sync was triggered by (a scanner pass,
        # or a new prompt after the completed turn). The settle's baseTurnId
        # is the live turn that just ended; the server uses it to reject a
        # stale sync outright.
        # A CLI user-stop is a terminal fact for its turn even when the final
        # assistant row still says tool_use/None; the partial reply is what the
        # user stopped to copy. Computed over the full chain, before the
        # completion walk, so a rebase cannot fall back to the previous turn.
        interrupted_turns = interrupted_turn_ids_from_messages(
            visible_messages, turn_ids
        )
        if local_session is not None:
            interrupted_turns |= local_session.interrupted_turn_ids
        completed_turn_id, last_visible_turn_id = turn_completion(
            visible_messages,
            turn_ids,
            interrupted_turns,
        )
        last_turn_id: str | None = None
        effective_base_turn_id = base_turn_id
        last_visible_has_assistant = (
            last_visible_turn_id is not None
            and turn_has_assistant_reply(
                visible_messages, turn_ids, last_visible_turn_id
            )
        )
        # A provisional scheduled turn persists its live -> history bridge at
        # turn end (and again from this sync). It is the only durable proof
        # that a transcript turn with an open final assistant was actually
        # ended by the runtime; use it on a restart before the settle read.
        persisted_anchor = await self.host.sync_state_read(
            provisional_anchor_key(session_id)
        )
        anchor_live: str | None = None
        anchor_history: str | None = None
        anchor_suppress = False
        if isinstance(persisted_anchor, Mapping):
            live_value = persisted_anchor.get("live")
            history_value = persisted_anchor.get("history")
            anchor_suppress = persisted_anchor.get("suppress") is True
            if (
                isinstance(live_value, str)
                and live_value
                and isinstance(history_value, str)
                and history_value
            ):
                anchor_live = live_value
                anchor_history = history_value
        visible_turn_ids = set(turn_ids.values())
        if anchor_suppress:
            # A command turn has no transcript id; the anchor written at its
            # terminal suppresses any history/rebase seed until the next
            # anchored turn clears it.
            last_turn_id = None
        elif base_turn_id == "":
            # Command settle: it has no transcript turn, so it must not seed
            # or replace any id (the previous turn's id is not its own).
            last_turn_id = None
        elif base_turn_id is None:
            # A scan/rebase has no settle to prove which turn just ended. The
            # persisted provisional anchor is that proof for the last
            # scheduled turn whose transcript final assistant was still open.
            if (
                anchor_history is not None
                and anchor_history in visible_turn_ids
                and last_visible_turn_id == anchor_history
            ):
                last_turn_id = anchor_history
                effective_base_turn_id = anchor_live
            elif (
                anchor_history is not None
                and anchor_history not in visible_turn_ids
            ):
                # The read predates the last provisional turn we know ended;
                # falling back to the previous completed turn would replace
                # that turn's live id on the Server.
                last_turn_id = None
            elif completed_turn_id is not None and (
                completed_turn_id == last_visible_turn_id
                or not last_visible_has_assistant
            ):
                # The last visible turn is the last completed one, or it has
                # no assistant at all and owns no footer.
                last_turn_id = completed_turn_id
        else:
            # The settle names the live turn. It may replace the Server's
            # stored id only when this read actually contains that turn:
            # either the base id itself is a visible turn id (user turn, or
            # a scheduled turn whose anchor was bound), or the live rows of
            # the base turn anchor to a transcript id that is visible (the
            # scheduled provisional -> deterministic re-key). A read that
            # predates the settled turn falls through: publishing the
            # previous completed id there would overwrite the live id and
            # the next sync could not tell it was the same-turn re-key.
            expected_turn_ids: set[str] = set()
            if base_turn_id in visible_turn_ids:
                expected_turn_ids.add(base_turn_id)
            else:
                expected_turn_ids |= (
                    _live_turn_history_ids(local_session, base_turn_id)
                    & visible_turn_ids
                )
            if (
                anchor_history is not None
                and anchor_live == base_turn_id
            ):
                # The persisted bridge is for this same settled turn; it
                # survives a missing live session.
                expected_turn_ids.add(anchor_history)
            if (
                last_visible_turn_id is not None
                and last_visible_turn_id in expected_turn_ids
            ):
                # The read includes the settled turn. Publish its transcript
                # id even when the final assistant reason is still open (a
                # failed or interrupted settle): the live runtime already
                # declared this turn over, and its own rows are what the
                # footer must match.
                last_turn_id = last_visible_turn_id
            elif (
                completed_turn_id is not None
                and base_turn_id == completed_turn_id
            ):
                # The settled turn completed earlier and a newer turn is
                # visible now; publishing the settled id is a no-op/re-key,
                # never an older turn replacing a newer live one.
                last_turn_id = completed_turn_id
        # A new turn can start during the transcript read; its partial reply
        # must not be declared ended by this pass. Re-check the live store
        # after the read instead of trusting only the entry gate.
        live_session = self.session_store.get(session_id, external_session_id)
        if live_session is not None and live_session.active_turn_id is not None:
            last_turn_id = None
        anchor_to_persist: dict[str, str] | None = None
        if (
            isinstance(base_turn_id, str)
            and base_turn_id
            and last_turn_id is not None
            and last_turn_id != base_turn_id
        ):
            # Remember the provisional re-key for a restart that happens
            # before the next history read. Written only after the sync is
            # accepted (commit), so a read that lost a race cannot leave a
            # mapping that a later rebase would trust.
            anchor_to_persist = {
                "live": base_turn_id,
                "history": last_turn_id,
            }
        published_items = (
            dict(live_session.timeline_items) if live_session is not None else None
        )
        turn_id_remap: dict[str, str] = {}
        tool_call_lookup, hidden_tool_use_ids = await asyncer.asyncify(
            _history_tool_call_context
        )(
            session,
            visible_messages,
            turn_ids=turn_ids,
        )
        client_message_matches = await _match_history_client_messages(
            session=session,
            messages=sync_messages,
            pending_messages=self.pending_messages,
            prefer_latest=rebased,
        )
        # The stopped-turn set above is computed over the full chain and
        # widened by the process's own live stops: an incremental window can
        # hold a stopped turn's last row without the marker that explains it,
        # and republishing it unstamped would erase the live stamp the client
        # is already showing.
        items = await asyncer.asyncify(_history_items_from_messages)(
            session,
            sync_messages,
            client_message_matches=client_message_matches,
            tool_call_lookup=tool_call_lookup,
            hidden_tool_use_ids=hidden_tool_use_ids,
            raw_scan=raw_scan,
            turn_ids=turn_ids,
            interrupted_turns=interrupted_turns,
            oracle=self.oracle,
            live_task_ids=(
                self.live_task_ids(session) if self.live_task_ids else frozenset()
            ),
            # D-B (zombie-agent-card §9): an incremental pass is bounded by the
            # previous cursor, so a raw-only notice written after that cursor
            # must be admitted even though its (raw-file) anchor is a row the
            # SDK view already surfaced. A rebase / first sync covers the whole
            # transcript and passes None — no boundary, so the old gate holds.
            window_origin_uuid=(
                previous_cursor.last_message_uuid
                if not rebased and previous_cursor is not None
                else None
            ),
            steering_native_ids=steering_native_ids,
            # The rows the live turn already published, so the projection keeps
            # their turn id instead of re-keying them to the transcript seed
            # (b1968 2026-12-04: a steer run as a provisional scheduled turn).
            # A copy taken here: the projection runs in a worker thread.
            published_items=published_items,
            turn_id_remap=turn_id_remap,
        )
        if turn_id_remap:
            # A row of the same transcript turn the live side never published
            # (history-only) follows its turn's live id too; otherwise it opens
            # a second bucket for one turn on the client.
            items = tuple(
                replace(
                    item,
                    turn_id=turn_id_remap[item.turn_id],
                    source={**item.source, "turnId": turn_id_remap[item.turn_id]},
                )
                if item.turn_id in turn_id_remap
                else item
                for item in items
            )
            # The rows kept the live turn id, so the id the Server stores as
            # the ended turn must be that same id, or the footer's turn and
            # the rows' turn disagree (b1968: rows and state on two ids).
            if last_turn_id is not None and last_turn_id in turn_id_remap:
                last_turn_id = turn_id_remap[last_turn_id]
            elif (
                last_turn_id is None
                and isinstance(base_turn_id, str)
                and base_turn_id
                and not anchor_suppress
                and last_visible_turn_id is not None
                and turn_id_remap.get(last_visible_turn_id) == base_turn_id
                and (live_session is None or live_session.active_turn_id is None)
            ):
                # The settled turn's own published rows are the last visible
                # turn of this read: that proves the read contains it, even
                # when its transcript seed is one the live anchors could not
                # predict (a steer the CLI persisted as a user row).
                last_turn_id = base_turn_id
            if last_turn_id is not None and last_turn_id == base_turn_id:
                # Nothing was re-keyed: no live -> history bridge to persist.
                anchor_to_persist = None
        items = _rekey_turn_result_text(
            items, self.turn_result_text_items, session_id
        )
        # D-A: adopt a store entry when this session carries an Agent card and
        # the store has none (or the entry is missing the cwd/external id the
        # oracle's probe needs). Cards only ever reach the store through the
        # live timeline-activity path, so a history-only session's card is
        # invisible to the sweep without this. Gated on "has an agent card" so
        # the store stays exactly as wide as the set the sweep must judge.
        self._adopt_store_entry_for_cards(
            session_id=session_id,
            external_session_id=external_session_id,
            session=session,
            items=items,
        )
        if (
            transcript_before is not None
            and _transcript_signature(transcript_path) != transcript_before
        ):
            # A turn's last rows landed after this read started. The rows are
            # still valid to publish, but the id would be one turn behind the
            # live id the Server just stored. The next sync picks it up.
            logger.debug(
                "Claude transcript changed during sync; dropping lastTurnId "
                "session_id={}",
                session_id,
            )
            last_turn_id = None
            effective_base_turn_id = None
            anchor_to_persist = None
        snapshot = RuntimeTimelineSnapshot(
            session_id=session_id,
            runtime="claude",
            external_session_id=external_session_id,
            items=items,
            complete=False,
            metadata={
                "source": "claude.history.sync",
                "messageCount": len(messages),
                "syncedMessageCount": len(sync_messages),
                "rebased": rebased,
                **(
                    {
                        "lastTurnId": last_turn_id,
                        **(
                            {"baseTurnId": effective_base_turn_id}
                            if effective_base_turn_id
                            else {}
                        ),
                    }
                    if last_turn_id
                    else {}
                ),
                # This batch is a cursor window over the chain: its order is
                # authoritative for the rows it names even though it does not
                # cover the whole session. Without it the Server can only
                # append a row the live path never published — a hook-error
                # tool result reaches it only here — to the end of the session,
                # after rows that belong later in the chain (2026-11-09).
                # The Server only renumbers from the first misordered suffix,
                # so an already-ordered window stays a no-op.
                "windowOrder": True,
                # The rebuild's own ordering time (the transcript's last
                # modification). The publisher prefers the discovered
                # session's value and falls back to this, so a backfilled old
                # row always carries a real time instead of ``now``.
                "orderingTime": session.ordering_time,
                "sdk": _sdk_session_metadata(info),
            },
        )

        async def commit() -> None:
            # `cursor` describes the chain we just read, so a rebased sync lands
            # on the new tail and the next pass is incremental again.
            await self.cursor_store.write(external_session_id, cursor)
            if pending_session_sync is not None:
                await self.sync_states.commit(pending_session_sync)
            self.session_store.mark_synced(session_id, external_session_id)
            # Only a published pass counts as this process's sync: a failed
            # history read must leave the next attempt a rebase.
            self.synced_sessions.add(external_session_id)
            if anchor_to_persist is not None:
                try:
                    await self.host.sync_state_write(
                        provisional_anchor_key(session_id),
                        anchor_to_persist,
                    )
                except Exception:  # noqa: BLE001
                    logger.exception(
                        "Claude provisional turn anchor write failed "
                        "session_id={}",
                        session_id,
                    )

        return PreparedSessionTimelineSync(snapshot=snapshot, commit=commit)

    def session_sync_commit(
        self,
        pending_session_sync: ClaudePendingSessionSync | None,
    ) -> Callable[[], Awaitable[None]] | None:
        if pending_session_sync is None:
            return None

        async def commit() -> None:
            await self.sync_states.commit(pending_session_sync)

        return commit

    def _adopt_store_entry_for_cards(
        self,
        *,
        session_id: str,
        external_session_id: str | None,
        session: ClaudeSession,
        items: tuple[RuntimeTimelineItem, ...],
    ) -> None:
        """Ensure a store entry exists for a session that carries an Agent card.

        D-A (zombie-agent-card §9): the 60s evidence sweep iterates
        ``session_store.sessions()``, and an Agent card only ever reaches the
        store through the live timeline-activity path — so a history-only
        session (never live-driven) has no store entry, its card is invisible
        to the sweep, and a stale card never closes. Adopt one here, carrying
        the very meta the oracle's probe needs (cwd + external id).

        Gated on "this session published an Agent card": a session with no such
        card has nothing the sweep can heal, and adopting every history session
        would widen the store (and perturb the library rotation's page
        accounting) for no benefit. A value the live transport already authored
        stays authoritative — ``ensure`` overwrites a truthy field, so only a
        MISSING one is filled (the G1 guard). ``ensure`` is a no-op on the
        idempotent repeat, so the adopt runs once per session that needs it.
        """

        if not any(_carries_agent_card(item) for item in items):
            return
        stored = self.session_store.get(session_id, external_session_id)
        self.session_store.ensure(
            session_id=session_id,
            external_session_id=(
                external_session_id
                if stored is None or not stored.external_session_id
                else None
            ),
            cwd=(session.cwd if stored is None or not stored.cwd else None),
            title=(session.title if stored is None or not stored.title else None),
            ordering_time=(
                session.ordering_time
                if stored is None or not stored.ordering_time
                else None
            ),
        )

    async def _read_history(
        self,
        external_session_id: str,
        cwd: str | None = None,
    ) -> tuple[object | None, tuple[object, ...]]:
        sdk = load_sdk(self.sdk_loader)
        info = await read_sdk_session_info(
            sdk,
            session_id=external_session_id,
            directory=cwd,
        )
        messages = await read_sdk_session_messages(
            sdk,
            session_id=external_session_id,
            directory=cwd,
        )
        return info, messages


def _rekey_turn_result_text(
    items: tuple[RuntimeTimelineItem, ...],
    bindings: Mapping[tuple[str, str], str],
    session_id: str,
) -> tuple[RuntimeTimelineItem, ...]:
    """Point a turn's rebuilt final reply at the live fallback's item id.

    The fallback published the result-envelope text under a turn-scoped id
    with no native message id (``_publish_result_text``); this rebuild is the
    first writer that knows the reply's real native message id. Reusing the
    live id here makes the Server upsert one row — the one the transcript
    names — instead of keeping the fallback and adding a second bubble.

    Only the LAST assistant body of the turn is its result text; a turn with
    no bound fallback (the reply streamed normally) is left untouched.
    """

    wanted = {
        turn_id: item_id
        for (bound_session, turn_id), item_id in bindings.items()
        if bound_session == session_id
    }
    if not wanted:
        return items
    last_body: dict[str, int] = {}
    for index, item in enumerate(items):
        if (
            item.session_id == session_id
            and item.type == "message"
            and item.role == "assistant"
            and item.turn_id in wanted
        ):
            last_body[item.turn_id] = index
    if not last_body:
        return items
    rekeyed = list(items)
    for turn_id, index in last_body.items():
        item_id = wanted[turn_id]
        if rekeyed[index].id != item_id:
            rekeyed[index] = replace(rekeyed[index], id=item_id)
    return tuple(rekeyed)


def _carries_agent_card(item: RuntimeTimelineItem) -> bool:
    """Whether this published item is an Agent call card (kind == agent_call).

    Inlined rather than imported from ``timeline.messages`` to keep this
    history module free of a reader→timeline import edge: the predicate is one
    field and the shape is fixed by the protocol.
    """

    if item.type != "tool":
        return False
    content = item.content
    return isinstance(content, Mapping) and content.get("kind") == "agent_call"


def _history_session(
    session_id: str,
    external_session_id: str,
    info: object | None,
    *,
    context_probe: ClaudeContextProbe | None = None,
) -> ClaudeSession:
    """The read-only projection session for one history rebuild.

    `context_probe` is the live session's engine report, carried over by the
    caller: this rebuild republishes the same item ids the live stream wrote
    (stable ids, last write wins), so a projection session without the probe
    would strip the calibrated `contextWindow` off every settled row — the
    client's context ring flashed during a turn and vanished at its settle
    (live symptom, 2026-10-08).
    """

    return ClaudeSession(
        session_id=session_id,
        external_session_id=external_session_id,
        title=_session_title(info),
        cwd=_string_attr(info, "cwd", "directory"),
        ordering_time=_timestamp_from_epoch(
            _sdk_session_metadata(info).get("last_modified")
        ),
        context_probe=context_probe,
    )
