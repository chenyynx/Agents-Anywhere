from __future__ import annotations

import asyncio
import hashlib
import json
import time
from collections.abc import AsyncIterator, Iterable, Mapping, Sequence
from contextlib import asynccontextmanager
from dataclasses import dataclass
from datetime import UTC, datetime, timedelta
from typing import Any

from loguru import logger
from sqlalchemy import and_, case, false, func, or_, select, text, tuple_, update
from sqlalchemy.ext.asyncio import AsyncConnection

from agent_server.core.models import SessionView, TimelineItem, TimelineItemIn
from agent_server.core.protocol import PROTOCOL_MAX_REVISION
from agent_server.core.timeline import (
    TimelineBatchWriteResult,
    TimelineItemWriteResult,
    chain_publication_order,
    chain_reorder_plan_with_diagnostics,
    latest_timeline_items_by_id,
    native_item_id_from_payload,
    next_timeline_item_revision,
    stored_time_for_live_rewrite,
    timeline_item_content_hash,
    timeline_item_from_runtime_input,
    timeline_item_from_snapshot,
    timeline_item_state_is_unchanged,
    timeline_message_group_key,
    timeline_snapshot_is_unchanged,
)
from agent_server.core.utc import utc_now
from agent_server.infra.db import session_active_runs as active_runs_t
from agent_server.infra.db import sessions as sessions_t
from agent_server.infra.db import timeline_items as timeline_items_t
from agent_server.infra.repositories.store_support import session_revision_fenced
from agent_server.infra.timeline_store import (
    DEFERRED_ANCHOR_SCAN_ROWS,
    DEFERRED_STUB_THRESHOLD_BYTES,
    DEFERRED_WINDOW_MAX_ROWS,
    TurnPage,
)

# One shared "the janitor proved nothing is due here" answer. ``changed=False``
# is what lets the publish layer skip a session-only envelope for a sweep that
# touched no row, exactly like an unchanged sync batch.
_JANITOR_NO_CHANGE = TimelineBatchWriteResult(items=(), changed=False)


class TimelineRepositoryMixin:
    async def reserve_timeline_sequence(
        self,
        *,
        session_id: str,
        mark_read_on_change: bool = False,
    ) -> int:
        """Reserve one session revision without writing a timeline row.

        The realtime ingest path uses this small atomic update before it pushes an
        item.  The comparatively expensive timeline row write can then be
        coalesced without changing the sequence already observed by clients.
        """

        async with self._timeline_lock(session_id), self._engine.begin() as conn:
            return await self._bump_session(
                conn,
                session_id,
                mark_read=mark_read_on_change,
            )

    async def lease_session_revision_range(
        self,
        *,
        session_id: str,
        count: int,
    ) -> tuple[int, int]:
        """Durably lease revisions for a low-latency Redis live counter.

        Leasing advances only the internal allocation high-water mark. The
        public ``sessions.seq`` cursor advances later, in the same transaction
        that materializes the buffered timeline projection.
        """

        if count <= 0:
            raise ValueError("session revision lease count must be positive")
        async with self._timeline_lock(session_id), self._engine.begin() as conn:
            allocated_floor = case(
                (
                    sessions_t.c.seq_allocated_high < sessions_t.c.seq,
                    sessions_t.c.seq,
                ),
                else_=sessions_t.c.seq_allocated_high,
            )
            leased_high = allocated_floor + count
            row = (
                await conn.execute(
                    update(sessions_t)
                    .where(
                        sessions_t.c.id == session_id,
                        allocated_floor <= PROTOCOL_MAX_REVISION - count,
                    )
                    .values(seq_allocated_high=leased_high)
                    .returning(sessions_t.c.seq_allocated_high)
                )
            ).first()
            if row is None:
                exists = (
                    await conn.execute(
                        select(sessions_t.c.id).where(sessions_t.c.id == session_id)
                    )
                ).first()
                if exists is None:
                    raise KeyError(session_id)
                raise OverflowError("session revision lease exceeds protocol limit")
        end = int(row.seq_allocated_high)
        return end - count + 1, end

    async def get_max_timeline_order_seq(self, session_id: str) -> int:
        async with self._timeline_lock(session_id), self._engine.connect() as conn:
            return await self._max_timeline_order_seq(conn, session_id)

    async def backfill_native_item_ids(
        self,
        *,
        batch_size: int = 1000,
        max_batches: int = 1000,
    ) -> int:
        """Refill ``native_item_id`` for rows the migration v2_42 did not cover.

        The migration backfills every row present when it ran; a row written by
        an older worker during a rolling upgrade (or a session restored from an
        old backup) can still carry NULL, and a NULL row is invisible to the
        intra-message corrector. This is idempotent and bounded — it pages by
        the ``(session_id, id)`` primary key, so a payload with no itemId cannot
        stall it — and is meant to be run best-effort at startup. Returns the
        number of rows refilled.

        The scan is restricted to rows that are still NULL: the predicate keeps
        startup from re-reading every payload in the table (hundreds of
        megabytes in production) to find the handful of rows a rolling upgrade
        missed, and it is served by the ``(session_id, native_item_id)`` index
        the migration builds. It is combined with — not replaced by — the
        primary-key cursor, which is what guarantees termination.
        """

        refilled = 0
        after_session = ""
        after_id = ""
        for _ in range(max_batches):
            async with self._engine.begin() as conn:
                rows = (
                    await conn.execute(
                        select(
                            timeline_items_t.c.session_id,
                            timeline_items_t.c.id,
                            timeline_items_t.c.payload_json,
                        )
                        .where(
                            timeline_items_t.c.native_item_id.is_(None),
                            or_(
                                timeline_items_t.c.session_id > after_session,
                                and_(
                                    timeline_items_t.c.session_id == after_session,
                                    timeline_items_t.c.id > after_id,
                                ),
                            ),
                        )
                        .order_by(
                            timeline_items_t.c.session_id,
                            timeline_items_t.c.id,
                        )
                        .limit(batch_size)
                    )
                ).all()
                if not rows:
                    return refilled
                updates: list[dict[str, Any]] = []
                for session_id, item_id, payload_json in rows:
                    after_session, after_id = session_id, item_id
                    native_item_id = native_item_id_from_payload(payload_json)
                    if native_item_id is None:
                        continue
                    updates.append(
                        {
                            "native_item_id": native_item_id,
                            "session_id": session_id,
                            "id": item_id,
                        }
                    )
                if updates:
                    await conn.execute(
                        text(
                            "UPDATE timeline_items SET native_item_id = :native_item_id "
                            "WHERE session_id = :session_id AND id = :id "
                            "AND native_item_id IS NULL"
                        ),
                        updates,
                    )
                    refilled += len(updates)
        return refilled

    async def deduplicate_message_identities(
        self,
        *,
        max_groups: int = 10_000,
    ) -> int:
        """Remove stored duplicate message rows (pre-fix live/history twins).

        A write heals the twins for its own key, but a group that is never
        written again would keep both rows forever — precisely the production
        duplicates the fix is meant to remove. This one-time, idempotent sweep
        finds every ``(session_id, native_item_id, role)`` message group with
        more than one id, keeps the first-written row and deletes the rest,
        advancing each affected session so a client refetches and drops the
        removed id. Returns the number of rows removed.
        """

        removed = 0
        # Advance a keyset cursor over the broken-group key so a group that is
        # healed (or keeps re-breaking) between probes is never re-scanned
        # forever: a whole pass visits each key at most once, in key order, and
        # ``max_groups`` bounds the number of distinct groups one pass heals.
        cursor: tuple[str, str, str | None] | None = None
        processed = 0
        while processed < max_groups:
            group = await self._next_duplicate_key(after=cursor)
            if group is None:
                return removed
            cursor = group
            processed += 1
            session_id, native_item_id, role = group
            # One broken group must not abort the whole sweep: a fence-acquire
            # timeout (Redis), a DB error, or any other per-group failure is
            # logged and the pass moves on — the same isolation app.py gives the
            # three passes. A failure here leaves THIS group's transaction rolled
            # back (nothing removed) and is retried on the next restart.
            try:
                removed += await self._deduplicate_one_message_group(
                    session_id, native_item_id, role
                )
            except asyncio.CancelledError:
                raise
            except Exception:  # noqa: BLE001 - see comment above
                logger.exception(
                    "timeline dedup group failed session_id={} native_item_id={} role={}",
                    session_id,
                    native_item_id,
                    role,
                )
        return removed

    async def _deduplicate_one_message_group(
        self,
        session_id: str,
        native_item_id: str,
        role: str | None,
    ) -> int:
        """Remove the twin rows of one ``(session, native_item_id, role)`` group.

        The outer per-session revision fence (which flushes any pending buffered
        projection for this session) is held BEFORE the Timeline/DB lock: a
        maintenance write that reserves a revision reaches the bound Redis range
        sealer, whose ownership guard requires exactly this fence. Taking the DB
        lock first would invert the lock order the live writers use. Returns the
        number of rows removed (0 when the group is already healthy).
        """

        deleted: tuple[str, ...] = ()
        rewritten: TimelineItem | None = None
        try:
            async with self._session_write_fence(session_id):
                async with self._timeline_lock(session_id), self._engine.begin() as conn:
                    rows = (
                        await conn.execute(
                            select(
                                timeline_items_t.c.id,
                                timeline_items_t.c.payload_json,
                            )
                            .where(
                                timeline_items_t.c.session_id == session_id,
                                timeline_items_t.c.type == "message",
                                timeline_items_t.c.native_item_id == native_item_id,
                                timeline_items_t.c.role.is_(role)
                                if role is None
                                else timeline_items_t.c.role == role,
                            )
                            .order_by(
                                timeline_items_t.c.updated_seq,
                                timeline_items_t.c.id,
                            )
                        )
                    ).all()
                    doomed = {row_id for row_id, _ in rows[1:]}
                    if doomed:
                        # Keep the canonical (first-written) id but adopt the
                        # NEWEST row's content, mirroring the live heal
                        # (``_converge_message_identities`` + the caller's
                        # upsert: same kept id, last-writer content). Without
                        # this the sweep would keep a partial/older row and
                        # permanently delete the final one — a data-loss
                        # asymmetry the heal never has, because the row is
                        # never written again for the sweep to repair.
                        canonical_id = rows[0][0]
                        newest = TimelineItem.model_validate_json(rows[-1][1])
                        canonical = TimelineItem.model_validate_json(rows[0][1])
                        if (
                            newest.id != canonical_id
                            and newest.contentHash != canonical.contentHash
                        ):
                            seq = await self._reserve_session_revisions(
                                conn,
                                session_id,
                                count=1,
                                mark_read=False,
                                touch_updated_at=False,
                            )
                            rewritten = newest.model_copy(
                                update={"id": canonical_id, "updatedSeq": seq}
                            )
                            await self.timeline.upsert_many(conn, [rewritten])
                        await self.timeline.delete_items(conn, session_id, doomed)
                        # The removal has no surviving row of its own to carry
                        # it, and this pass must not count as the session being
                        # talked about (see the janitor precedent): do not touch
                        # ``sessions.updated_at``.
                        await self._bump_session(
                            conn, session_id, mark_read=False, touch_updated_at=False
                        )
                        deleted = tuple(sorted(doomed))
                if deleted:
                    # Publish after the DB transaction commits but while the
                    # revision fence is still held — a removal has no surviving
                    # item to carry it, so it must reach the client (and the
                    # rewritten canonical row rides along when content moved).
                    # Contained: the deletion is durable and the fence-exit
                    # refetch still carries it, so a publish failure must not
                    # discard the count or abort the sweep.
                    try:
                        await self._publish_session_revision_result(
                            session_id,
                            operation="deduplicate_message_identities",
                            result=TimelineBatchWriteResult(
                                items=(rewritten,) if rewritten is not None else (),
                                changed=rewritten is not None,
                                deleted=deleted,
                            ),
                        )
                    except Exception:  # noqa: BLE001 - see comment above
                        logger.exception(
                            "timeline dedup publish failed session_id={} deleted={}",
                            session_id,
                            deleted,
                        )
        except asyncio.CancelledError:
            raise
        except Exception:  # noqa: BLE001 - the fence-exit recovery publish can
            # also fail through a broken broker; the deletion (if any) is already
            # durable, so log and still report the rows this group removed.
            logger.exception(
                "timeline dedup fence failed session_id={} deleted={}",
                session_id,
                deleted,
            )
        return len(deleted)

    async def repair_intra_message_order(
        self,
        *,
        batch_size: int = 500,
        max_batches: int = 10_000,
    ) -> int:
        """Repair stored message-group order the write paths never saw again.

        The intra-message corrector only runs on a write. A message whose rows
        are already stored out of ``RBT`` order (body before its reasoning, or
        a tool row before the body, or tools out of ``blockIndex`` order) — and
        which is never written again — keeps the broken order forever
        (production: 57 groups across history-rebuilt rows). This one-time
        sweep finds those groups and repacks them with the same
        ``_repack_intra_message_group`` the live paths use, so a repaired group
        is indistinguishable from one a write had healed.

        Bounded, quiet and idempotent. Group keys are paged by
        ``(session_id, coalesce(native_message_id, native_item_id))`` —
        ``timeline_message_group_key`` — so a message's tool rows (keyed by
        ``native_message_id``) and its body/reasoning rows (keyed by
        ``native_item_id``) page as one group. Each page's rows are read in ONE
        query; the expensive write path (a per-session lock plus a repack) runs
        only for the handful of actually-broken groups — a healthy database does
        a linear read and no writes. Re-running finds nothing broken (the
        corrector is strict). Returns the number of rows moved.
        """

        group_key_expr = _timeline_message_group_key_expr()
        moved = 0
        after_session = ""
        after_key = ""
        for _ in range(max_batches):
            async with self._engine.connect() as conn:
                keys = (
                    await conn.execute(
                        select(
                            timeline_items_t.c.session_id,
                            group_key_expr,
                        )
                        .where(
                            group_key_expr.is_not(None),
                            or_(
                                timeline_items_t.c.session_id > after_session,
                                and_(
                                    timeline_items_t.c.session_id == after_session,
                                    group_key_expr > after_key,
                                ),
                            ),
                        )
                        .group_by(
                            timeline_items_t.c.session_id,
                            group_key_expr,
                        )
                        .order_by(
                            timeline_items_t.c.session_id,
                            group_key_expr,
                        )
                        .limit(batch_size)
                    )
                ).all()
                if not keys:
                    return moved
                after_session = keys[-1][0]
                after_key = keys[-1][1]
                # One read for every row in this page's groups, classified in
                # memory so only genuinely broken groups reach the write path.
                broken = await self._broken_groups_in_page(conn, keys)
            for session_id, group_key in broken:
                # Isolate each broken group: a fence-acquire timeout, DB error,
                # or repack failure is logged and the page continues, so one
                # stubborn group cannot abort the rest of the sweep.
                try:
                    moved += await self._repair_one_intra_message_group(
                        session_id, group_key
                    )
                except asyncio.CancelledError:
                    raise
                except Exception:  # noqa: BLE001 - see comment above
                    logger.exception(
                        "timeline order repair group failed session_id={} "
                        "group_key={}",
                        session_id,
                        group_key,
                    )
        return moved

    async def _broken_groups_in_page(
        self,
        conn: AsyncConnection,
        keys: list[tuple[str, str]],
    ) -> list[tuple[str, str]]:
        """The page's message groups whose stored order is not the target order.

        Filters by the composite key (``tuple_ IN`` over
        ``(session_id, group_key)``), not the group key alone, so the query
        touches only this page's rows. Rows are re-keyed in Python from their
        own two ids (``timeline_message_group_key``) and classified with the
        same ``_intra_message_target_rows`` the writer uses, so a group the
        sweep flags as broken is exactly one the repack will move — and a group
        the target helper refuses (a tool row missing its block index, or an
        already-correct group) is never flagged.
        """

        group_key_expr = _timeline_message_group_key_expr()
        rows = (
            await conn.execute(
                select(
                    timeline_items_t.c.session_id,
                    timeline_items_t.c.id,
                    timeline_items_t.c.type,
                    timeline_items_t.c.order_seq,
                    timeline_items_t.c.native_message_id,
                    timeline_items_t.c.native_item_id,
                    timeline_items_t.c.payload_json,
                ).where(
                    tuple_(
                        timeline_items_t.c.session_id,
                        group_key_expr,
                    ).in_(keys),
                )
            )
        ).all()
        groups: dict[tuple[str, str], dict[str, _IntraMessageGroupRow]] = {}
        for (
            session_id,
            row_id,
            row_type,
            order_seq,
            native_message_id,
            native_item_id,
            payload_json,
        ) in rows:
            group_key = timeline_message_group_key(native_message_id, native_item_id)
            if group_key is None:
                continue
            kind, block_index = _stored_intra_message_row(row_type, payload_json)
            if kind is None:
                continue
            groups.setdefault((session_id, group_key), {})[row_id] = (
                _IntraMessageGroupRow(
                    id=row_id,
                    kind=kind,
                    order_seq=int(order_seq),
                    stored=None,
                    block_index=block_index,
                    content_block_index=_stored_intra_message_content_index(
                        payload_json
                    ),
                    content_block_index_source=_stored_content_block_index_source(
                        payload_json
                    ),
                )
            )
        broken: list[tuple[str, str]] = []
        for key, group in groups.items():
            if _intra_message_target_rows(group) is not None:
                broken.append(key)
        return broken

    async def _repair_one_intra_message_group(
        self,
        session_id: str,
        group_key: str,
    ) -> int:
        """Repack one stored group in place, if it is broken. Returns rows moved."""

        # Outer revision fence first (it flushes this session's pending buffered
        # projection and owns the Redis range lock the reserve below reaches),
        # then the Timeline/DB lock — the same order every live writer uses.
        moved: list[TimelineItem] = []
        try:
            async with self._session_write_fence(session_id):
                async with self._timeline_lock(session_id), self._engine.begin() as conn:
                    group = await self._load_intra_message_group(
                        conn, session_id, group_key
                    )
                    if not group:
                        return 0
                    corrected = await self._repack_intra_message_group(
                        conn,
                        session_id,
                        [{row.id: row for row in group}],
                        logger_context=(session_id, group_key),
                    )
                    if corrected is None:
                        return 0  # healthy: the corrector is strict
                    # The corrected rows are stored siblings; rewrite them with a
                    # fresh revision so an incrementally reading client replays the
                    # move, and bump the session so a publisher carries the change.
                    first_seq = await self._reserve_session_revisions(
                        conn,
                        session_id,
                        count=len(corrected),
                        mark_read=False,
                        touch_updated_at=False,
                    )
                    by_id = {row.id: row for row in group}
                    for offset, (row_id, new_order_seq) in enumerate(
                        sorted(corrected.items())
                    ):
                        stored = by_id[row_id].stored
                        if stored is None:
                            continue
                        moved.append(
                            stored.model_copy(
                                update={
                                    "orderSeq": new_order_seq,
                                    "updatedSeq": first_seq + offset,
                                }
                            )
                        )
                    if moved:
                        await self.timeline.upsert_many(conn, moved)
                        # No extra session bump: ``_reserve_session_revisions``
                        # above already advanced ``sessions.seq`` to (and past)
                        # every moved row's ``updatedSeq``, so ``seq >= max(updated_seq)``
                        # already holds and the revision is spent. A further bump
                        # (which the dedup path needs, because a removal has no
                        # surviving row to carry it) would only waste a revision.
                if moved:
                    # Publish the moves after the transaction commits but while the
                    # revision fence is still held, so an incrementally reading
                    # client replays the reorder instead of waiting for a later flush.
                    # A publish failure is contained and logged (the move IS durable;
                    # the fence-exit refetch still carries it) so one broken broker
                    # call cannot abort the rest of the repair sweep.
                    try:
                        await self._publish_session_revision_result(
                            session_id,
                            operation="repair_intra_message_order",
                            result=TimelineBatchWriteResult(
                                items=tuple(moved),
                                changed=True,
                            ),
                        )
                    except Exception:  # noqa: BLE001 - see the dedup publish guard
                        logger.exception(
                            "timeline order repair publish failed session_id={} "
                            "group_key={} moved={}",
                            session_id,
                            group_key,
                            len(moved),
                        )
        except asyncio.CancelledError:
            raise
        except Exception:  # noqa: BLE001 - the fence-exit recovery publish can
            # also fail through a broken broker; the move (if any) is already
            # durable, so log and still report the rows this group moved.
            logger.exception(
                "timeline order repair fence failed session_id={} "
                "group_key={} moved={}",
                session_id,
                group_key,
                len(moved),
            )
        return len(moved)

    async def _next_duplicate_key(
        self,
        *,
        after: tuple[str, str, str | None] | None = None,
    ) -> tuple[str, str, str | None] | None:
        """The next ``(session, native_item_id, role)`` message group with more
        than one stored id, or ``None`` when none remains.

        ``after`` is an exclusive keyset cursor over the triple; it lets a sweep
        visit each broken group at most once per pass even when a group keeps
        holding duplicates, so a single stubborn group cannot stall the pass.

        ``role`` is nullable, so the last cursor segment cannot be a plain
        ``role > after_role`` comparison — SQLAlchemy rejects ``> None`` at
        query-construction time, and a NULL role never satisfies any ``>`` / ``<``
        comparison. The ordering is therefore pinned with an explicit
        ``NULLS LAST`` (portable on SQLite >= 3.30 and PostgreSQL) so the two
        engines agree on where NULL sorts; otherwise SQLite (NULLs first) and
        PostgreSQL (NULLs last) would walk the same data in different orders,
        and a NULL-role cursor position would mean different things on each. With
        NULLs last, the role continuation past a string cursor must include the
        NULL-role group of the same key explicitly, and a NULL cursor is the last
        role of its key (nothing remains in that key).
        """

        query = (
            select(
                timeline_items_t.c.session_id,
                timeline_items_t.c.native_item_id,
                timeline_items_t.c.role,
            )
            .where(
                timeline_items_t.c.type == "message",
                timeline_items_t.c.native_item_id.is_not(None),
            )
            .group_by(
                timeline_items_t.c.session_id,
                timeline_items_t.c.native_item_id,
                timeline_items_t.c.role,
            )
            .having(func.count(func.distinct(timeline_items_t.c.id)) > 1)
            .order_by(
                timeline_items_t.c.session_id,
                timeline_items_t.c.native_item_id,
                timeline_items_t.c.role.asc().nulls_last(),
            )
            .limit(1)
        )
        if after is not None:
            after_session, after_native, after_role = after
            if after_role is None:
                # NULL sorts last, so this is the final role of its key: no
                # same-key continuation can remain.
                same_key_continuation = false()
            else:
                # Strictly-greater roles, plus the NULL-role group which sorts
                # after every string under NULLS LAST (a NULL role can never
                # satisfy ``>``, so it must be named explicitly).
                same_key_continuation = or_(
                    timeline_items_t.c.role > after_role,
                    timeline_items_t.c.role.is_(None),
                )
            query = query.where(
                or_(
                    timeline_items_t.c.session_id > after_session,
                    and_(
                        timeline_items_t.c.session_id == after_session,
                        timeline_items_t.c.native_item_id > after_native,
                    ),
                    and_(
                        timeline_items_t.c.session_id == after_session,
                        timeline_items_t.c.native_item_id == after_native,
                        same_key_continuation,
                    ),
                )
            )
        async with self._engine.connect() as conn:
            group = (await conn.execute(query)).first()
        if group is None:
            return None
        return group[0], group[1], group[2]

    async def persist_buffered_timeline_items(
        self,
        *,
        session_id: str,
        items: list[TimelineItem],
        source_observed_at: str | None = None,
        mark_read_on_change: bool = False,
    ) -> TimelineBatchWriteResult:
        """Persist pre-sequenced realtime items without allocating new revisions.

        A complete snapshot is a reset fence.  Buffered items accepted before
        that fence must not be able to reintroduce rows removed by the snapshot.
        Older delayed writes are also ignored when a newer value for the same ID
        is already durable (for example after two server instances race to
        flush the same shared buffer).
        """

        async with self._timeline_lock(session_id):
            # Converge a message's duplicate live/history ids onto the canonical
            # (first-written) id before any id-keyed math, so the read set, the
            # change detection, the published push and the durable row all speak
            # the same id.
            async with self._engine.connect() as conn:
                items, converged_deletions = await self._converge_message_identities(
                    conn,
                    session_id,
                    items,
                )
            current_items = await self.timeline.read_many(
                session_id,
                {item.id for item in items},
            )
            current_by_id = {item.id: item for item in current_items}
            # A live rewrite carries one frame and cannot declare the absolute
            # content index; it must not erase the one a history/repair write
            # already stored, or the group falls back to RBT for the rest of
            # the session (pp 2026-11-19).
            items = [
                _preserve_content_block_index(current_by_id.get(item.id), item)
                for item in items
            ]
            incoming_by_id = {
                item.id: item
                for item in sorted(items, key=lambda value: value.updatedSeq)
            }
            async with self._engine.begin() as conn:
                row = (
                    await conn.execute(
                        select(
                            sessions_t.c.timeline_reset_seq,
                            sessions_t.c.seq,
                            sessions_t.c.last_read_seq,
                            sessions_t.c.latest_turn_end_seq,
                        ).where(sessions_t.c.id == session_id)
                    )
                ).first()
                if row is None:
                    raise KeyError(session_id)
                if converged_deletions:
                    # Remove the converged twins BEFORE the order pass and the
                    # published-set build, so a row that is about to disappear
                    # never takes part in the intra-message invariant (it would
                    # otherwise be counted as a second body row and even pushed
                    # back to the client with a fresh revision).
                    await self.timeline.delete_items(
                        conn, session_id, converged_deletions
                    )
                timeline_reset_seq = int(row.timeline_reset_seq or 0)
                persistable_items = [
                    item
                    for item in incoming_by_id.values()
                    if item.updatedSeq > timeline_reset_seq
                    and (
                        (existing := current_by_id.get(item.id)) is None
                        or item.updatedSeq >= existing.updatedSeq
                    )
                ]
                changed_items = [
                    item
                    for item in persistable_items
                    if (
                        (existing := current_by_id.get(item.id)) is None
                        or item.updatedSeq > existing.updatedSeq
                        or (
                            item.updatedSeq == existing.updatedSeq
                            and item.model_dump() != existing.model_dump()
                        )
                    )
                ]
                await update_source_observed_at(
                    conn,
                    session_id=session_id,
                    source_observed_at=source_observed_at,
                )
                # A late live sibling must land inside the message it belongs
                # to instead of the session tail (2026-11-10: eight sessions
                # held one tool_result appended after the final answer). The
                # placement uses the same insert-only chain plan as history
                # sync; a plain new message has no stored group and keeps the
                # append order chosen at accept time.
                placement_movers: list[TimelineItem] = []
                placement_moved_batch: set[str] = set()
                placement_mover_orders: dict[str, int] = {}
                placement_candidates = [
                    index
                    for index, item in enumerate(changed_items)
                    if current_by_id.get(item.id) is None
                    and _live_item_may_join_group(item)
                ]
                group_cache: dict[str, list[_IntraMessageGroupRow]] = {}
                if placement_candidates:
                    # The batch's own accepted orders are already published,
                    # so the plan must treat their slots as occupied (and may
                    # renumber them like any other row: they get a fresh
                    # revision below).
                    index_by_id = {
                        item.id: index for index, item in enumerate(changed_items)
                    }
                    placement_orders = {
                        item.id: item.orderSeq for item in changed_items
                    }
                    placement_max_order = await self._max_timeline_order_seq(
                        conn, session_id
                    )
                    for index in placement_candidates:
                        candidate = changed_items[index]
                        placement = await self._plan_live_sibling_order(
                            conn,
                            session_id,
                            candidate,
                            provisional_order=candidate.orderSeq,
                            overlay=placement_orders,
                            max_order_seq=placement_max_order,
                            group_cache=group_cache,
                        )
                        if placement is None:
                            continue
                        new_order, mover_orders = placement
                        if new_order != candidate.orderSeq:
                            changed_items[index] = candidate.model_copy(
                                update={"orderSeq": new_order}
                            )
                            placement_moved_batch.add(candidate.id)
                        placement_orders[candidate.id] = new_order
                        for mover_id, mover_order in mover_orders.items():
                            placement_orders[mover_id] = mover_order
                            mover_index = index_by_id.get(mover_id)
                            if mover_index is not None:
                                changed_items[mover_index] = changed_items[
                                    mover_index
                                ].model_copy(update={"orderSeq": mover_order})
                                placement_moved_batch.add(mover_id)
                            else:
                                placement_mover_orders[mover_id] = mover_order
                    if placement_mover_orders:
                        movers = await self.timeline.read_many(
                            session_id, set(placement_mover_orders)
                        )
                        placement_movers = [
                            mover.model_copy(
                                update={
                                    "orderSeq": placement_mover_orders[mover.id]
                                }
                            )
                            for mover in movers
                        ]
                # Apply the placement's moved rows before the RBT pass: the
                # incoming row can take the slot a stored sibling still holds,
                # and the corrector must see the final numbers rather than a
                # transient collision (which would move the whole message
                # group to the session tail).
                pre_written_movers: list[TimelineItem] = []
                if placement_movers or placement_moved_batch:
                    pre_revision: dict[str, TimelineItem] = {
                        mover.id: mover for mover in placement_movers
                    }
                    for item in changed_items:
                        if item.id in placement_moved_batch:
                            pre_revision[item.id] = item
                    if pre_revision:
                        first_placement_seq = (
                            await self._reserve_session_revisions(
                                conn,
                                session_id,
                                count=len(pre_revision),
                                mark_read=False,
                                touch_updated_at=False,
                            )
                        )
                        revised_pre = {
                            row_id: mover.model_copy(
                                update={"updatedSeq": first_placement_seq + offset}
                            )
                            for offset, (row_id, mover) in enumerate(
                                pre_revision.items()
                            )
                        }
                        durable_movers = [
                            revised_pre[mover.id] for mover in placement_movers
                        ]
                        if durable_movers:
                            await self.timeline.upsert_many(conn, durable_movers)
                            pre_written_movers = durable_movers
                            # The cached groups hold the pre-move order_seq;
                            # the corrector must reload them.
                            group_cache.clear()
                        changed_items = [
                            revised_pre.get(item.id, item)
                            for item in changed_items
                        ]
                        placement_movers = []
                        placement_moved_batch = set()
                # A message's reasoning rows and its body row can arrive in one
                # flush; enforce the invariant across the batch after every
                # order_seq is known. In-batch rows are corrected in place; a
                # durable sibling the batch did not carry comes back to be
                # rewritten (with a fresh revision so `list_since` replays the
                # move to clients that reconnect).
                sibling_movers = await self._apply_intra_message_order_batch(
                    conn,
                    session_id,
                    changed_items,
                    stored_groups=group_cache,
                )
                # Every row whose order moved after a client may have seen its
                # previous position needs a fresh revision: the stored rows the
                # plan renumbered, the ones the RBT corrector repacked, and a
                # batch row accept had already published at its append order.
                revision_by_id: dict[str, TimelineItem] = {
                    mover.id: mover for mover in placement_movers
                }
                for mover in sibling_movers:
                    revision_by_id[mover.id] = mover
                for item in changed_items:
                    if item.id in placement_moved_batch:
                        revision_by_id[item.id] = item
                moved_items = list(revision_by_id.values())
                if moved_items:
                    first_mover_seq = await self._reserve_session_revisions(
                        conn,
                        session_id,
                        count=len(moved_items),
                        mark_read=False,
                        touch_updated_at=False,
                    )
                    revised = [
                        mover.model_copy(
                            update={"updatedSeq": first_mover_seq + index}
                        )
                        for index, mover in enumerate(moved_items)
                    ]
                    mover_ids = {mover.id for mover in revised}
                    changed_items = [
                        item for item in changed_items if item.id not in mover_ids
                    ] + revised
                await self.timeline.upsert_many(conn, changed_items)
                # The push must carry the corrected order, so rebuild the
                # published set from the corrected rows (the corrector replaced
                # the in-batch entries wholesale; ``persistable_items`` still
                # holds the pre-correction order). A moved durable sibling is
                # not in ``persistable_items`` (it was not in the batch), so it
                # is appended explicitly — a client must receive the move.
                changed_by_id = {item.id: item for item in changed_items}
                published_items = [
                    changed_by_id.get(item.id, item) for item in persistable_items
                ]
                if moved_items or pre_written_movers:
                    published_ids = {item.id for item in published_items}
                    published_items = [
                        *published_items,
                        *(
                            item
                            for item in [*changed_items, *pre_written_movers]
                            if item.id not in published_ids
                        ),
                    ]
                accepted_watermark = max(
                    [int(row.seq)]
                    + [item.updatedSeq for item in changed_items]
                )
                if accepted_watermark > int(row.seq):
                    session_values: dict[str, Any] = {
                        "seq": accepted_watermark,
                        "updated_seq": accepted_watermark,
                        "updated_at": utc_now(),
                    }
                    if mark_read_on_change and int(row.latest_turn_end_seq or 0) <= int(
                        row.last_read_seq or 0
                    ):
                        session_values["last_read_seq"] = accepted_watermark
                    await conn.execute(
                        update(sessions_t)
                        .where(sessions_t.c.id == session_id)
                        .values(**session_values)
                    )
                if converged_deletions:
                    # A removal must always advance the session revision, and
                    # this runs AFTER the accepted-watermark write so it cannot
                    # be undone by it. The publisher skips an envelope whose
                    # ``nextSeq`` does not exceed ``published_through`` (a no-op
                    # flush), and the buffered accept path has already published
                    # and marked the changed rows' revision — so without this
                    # bump a flush that removes a twin *and* carries changed
                    # rows would publish nothing, and the client would never
                    # hear the deletion (no refetch, no gap). Pure heal needs it
                    # too: a removal with no surviving item has nothing else to
                    # carry it.
                    await self._bump_session(conn, session_id, mark_read=False)
        return TimelineBatchWriteResult(
            items=tuple(published_items),
            changed=bool(changed_items),
            deleted=tuple(sorted(converged_deletions)),
        )

    @session_revision_fenced
    async def sync_timeline_items(
        self,
        *,
        session_id: str,
        items: list[TimelineItemIn],
        source_observed_at: str | None = None,
        mark_read_on_change: bool = False,
        prune_orphan_agent_calls: bool = False,
        reorder_from_batch: bool = False,
    ) -> TimelineBatchWriteResult:
        """Apply a Runtime-owned incremental timeline batch by stable item ID.

        Side effects:
        - updates source observation time when supplied
        - inserts or updates only IDs present in this batch
        - reserves one consecutive session revision per changed item
        - ``prune_orphan_agent_calls`` additionally removes agent-call card
          rows the batch does not cover, when every task they name is covered
          by the batch itself (a full-history rebuild superseding older
          projection generations; see ``_prune_orphan_agent_call_rows``)
        - ``reorder_from_batch`` treats the batch as the authoritative chain
          order: a new row is inserted between its stored batch neighbours.
          When the integer range is full, the smallest block around the
          insertion point is renumbered in its existing order; rows outside
          that block keep their exact position (see
          ``chain_reorder_plan_with_diagnostics``).
        """

        async with self._timeline_lock(session_id):
            # Converge duplicate live/history message ids onto the canonical
            # (first-written) id before any id-keyed math, so a later write of
            # the same logical message updates the one canonical row in place
            # instead of upserting a twin under a freshly-derived id.
            async with self._engine.connect() as conn:
                items, converged_deletions = await self._converge_message_identities(
                    conn,
                    session_id,
                    items,
                )
            incoming_by_id = latest_timeline_items_by_id(items)
            current_items = await self.timeline.read_many(
                session_id,
                set(incoming_by_id),
            )
            current_by_id = {item.id: item for item in current_items}
            # A row that cannot declare the absolute content index (an old
            # desktop connector, a fold rebuild) must not strip the one a
            # history write already stored (pp 2026-11-19).
            incoming_by_id = {
                item_id: _preserve_content_block_index(
                    current_by_id.get(item_id), item
                )
                for item_id, item in incoming_by_id.items()
            }
            reorder: dict[str, int] = {}
            order_changed: set[str] = set()
            moved_existing_ids: list[str] = []
            stored_order: dict[str, int] | None = None
            plan = None
            if reorder_from_batch:
                # Doomed twins take no part in the plan: they are deleted in
                # this same transaction, and a moved row is rewritten from its
                # stored payload — renumbering a twin would resurrect it right
                # after the delete.
                stored_order = {
                    item_id: order_seq
                    for item_id, order_seq in (
                        await self.timeline.order_entries(session_id)
                    ).items()
                    if item_id not in converged_deletions
                }
                plan = chain_reorder_plan_with_diagnostics(
                    stored_order=list(stored_order.items()),
                    batch_ids=list(incoming_by_id),
                )
                reorder = plan.plan
                if plan.tail_anchored or plan.skewed_anchors:
                    # A row the batch names but cannot place between stored
                    # neighbours is appended, never guessed into place. Keep
                    # the ids visible: the 2026-11-10 incident needed a DB
                    # dig to learn which rows were stranded.
                    logger.warning(
                        "timeline chain plan has unplaceable rows "
                        "session_id={} batch_items={} tail_anchored={} "
                        "skewed_anchors={}",
                        session_id,
                        plan.batch_items,
                        list(plan.tail_anchored[:5]),
                        list(plan.skewed_anchors[:5]),
                    )
                order_changed = {
                    item_id
                    for item_id, order_seq in reorder.items()
                    if stored_order.get(item_id) is not None
                    and stored_order[item_id] != order_seq
                }
                # When a run has no free integer between its anchors the plan
                # renumbers the smallest block of stored rows around it (see
                # ``chain_reorder_plan_with_diagnostics``). Those rows are
                # written from their stored payload with only the position
                # changed; rows outside that block keep their numbers.
                moved_existing_ids = [
                    item_id
                    for item_id in order_changed
                    if item_id not in incoming_by_id
                ]
                # The publication order is computed below, after the
                # intra-message corrector has settled every final position:
                # publishing a row into a slot a not-yet-moved stored row still
                # holds redraws the client's grouping around a duplicate
                # orderSeq (device 2026-11-20 18:37: step groups flashed
                # 50→59→50 in 250 ms).
            changed_inputs = [
                item
                for item_id, item in incoming_by_id.items()
                if item_id in order_changed
                or (existing := current_by_id.get(item_id)) is None
                or not timeline_item_state_is_unchanged(existing, item)
            ]
            if not changed_inputs and not moved_existing_ids:
                # The batch carries no item change, but it may still have healed
                # a live/history twin (a duplicate row removed with no item write
                # of its own), or pruned orphan cards, or refreshed the source
                # observation time. A batch with none of those opens no
                # transaction at all — the healthy incremental sync stays as
                # cheap as it was before this heal existed.
                if (
                    converged_deletions
                    or prune_orphan_agent_calls
                    or source_observed_at is not None
                ):
                    async with self._engine.begin() as conn:
                        await update_source_observed_at(
                            conn,
                            session_id=session_id,
                            source_observed_at=source_observed_at,
                        )
                        pruned: list[str] = []
                        if prune_orphan_agent_calls:
                            pruned = await self._prune_orphan_agent_call_rows(
                                conn,
                                session_id=session_id,
                                covered_by_id=incoming_by_id,
                            )
                        if converged_deletions or pruned:
                            await self.timeline.delete_items(
                                conn, session_id, converged_deletions
                            )
                            # Deletions with no item write of their own must
                            # still advance the session so a refetch reaches
                            # clients that already hold the removed rows. The
                            # bump is for the refetch only: a deletion is not
                            # content the user has now seen, so it must never
                            # consume the unread badge (R2, red-team review).
                            await self._bump_session(
                                conn,
                                session_id,
                                mark_read=False,
                            )
                return TimelineBatchWriteResult(
                    items=(),
                    changed=False,
                    deleted=tuple(sorted(converged_deletions)),
                )

            if reorder:
                logger.info(
                    "timeline chain insert session_id={} inserted_rows={} "
                    "renumbered_stored={} uncovered_moved={} batch_items={}",
                    session_id,
                    len(reorder),
                    plan.renumbered_stored if plan is not None else 0,
                    len(moved_existing_ids),
                    len(incoming_by_id),
                )
            moved_rows = (
                await self.timeline.read_many(session_id, set(moved_existing_ids))
                if moved_existing_ids
                else []
            )
            now = utc_now()
            changed_items: list[TimelineItem] = []
            async with self._engine.begin() as conn:
                await update_source_observed_at(
                    conn,
                    session_id=session_id,
                    source_observed_at=source_observed_at,
                )
                if converged_deletions:
                    # Remove converged twins before the order pass, so a row
                    # about to disappear is never counted as a second body row
                    # of the group (which would move it and re-publish it).
                    await self.timeline.delete_items(
                        conn, session_id, converged_deletions
                    )
                max_order_seq = await self._max_timeline_order_seq(conn, session_id)
                normalized_by_id: dict[str, TimelineItem] = {}
                for item in changed_inputs:
                    existing = current_by_id.get(item.id)
                    planned_order = reorder.get(item.id)
                    if planned_order is not None:
                        order_seq = planned_order
                    elif existing is not None:
                        order_seq = existing.orderSeq
                    elif item.orderSeq > max_order_seq:
                        order_seq = item.orderSeq
                    else:
                        order_seq = max_order_seq + 1
                    max_order_seq = max(max_order_seq, order_seq)
                    normalized = timeline_item_from_runtime_input(
                        item,
                        # Provisional; one reservation below assigns the whole
                        # trail so every row lands in a slot a previous row
                        # vacated.
                        updated_seq=0,
                        now=now,
                        existing=existing,
                        order_seq=order_seq,
                        revision=next_timeline_item_revision(item, existing),
                        # Sync batches are history rebuilds: a rewrite that
                        # declares no time keeps the stored one instead of
                        # jumping to now (which would move the session to the
                        # top of the sidebar). The live single-item path above
                        # still advances its time on every write.
                        fallback_updated_at=(
                            existing.updatedAt if existing is not None else None
                        ),
                    )
                    normalized_by_id[item.id] = normalized
                # Uncovered rows a chain rebuild pushes forward keep their
                # payload and gain only a new position (and a revision below);
                # a client that streams changes must learn the new order too.
                for row in moved_rows:
                    normalized_by_id[row.id] = row.model_copy(
                        update={"orderSeq": reorder[row.id]}
                    )
                # A message's reasoning rows and its body row can arrive in one
                # batch; enforce the intra-message order across the batch after
                # every order_seq is known. In-batch rows are corrected in
                # place; corrected on-disk siblings come back for this write.
                # This runs before the publication trail is fixed because the
                # correction may change an in-batch row's final position.
                provisional = list(normalized_by_id.values())
                sibling_movers = await self._apply_intra_message_order_batch(
                    conn,
                    session_id,
                    provisional,
                )
                sibling_ids: set[str] = set()
                if sibling_movers:
                    # The intra-message corrector can move an on-disk sibling
                    # the batch itself does not name. That is a separate
                    # invariant repair, not part of the insert plan; keep the
                    # count visible so a tail fallback is never silent.
                    logger.info(
                        "timeline intra-message repair moved stored siblings "
                        "session_id={} count={}",
                        session_id,
                        len(sibling_movers),
                    )
                    sibling_ids = {item.id for item in sibling_movers}
                positioned = [
                    item for item in provisional if item.id not in sibling_ids
                ]
                # One dependency graph over every row this write publishes.
                # The corrector's siblings are displaced just like the plan's
                # movers; ordering them only among themselves still lets a
                # batch row take a slot a sibling has not vacated yet
                # (red-team reproduction: body@10, reasoning@11..12 + a new
                # reasoning row landed on 12 before row 12 moved). Publish so
                # every row lands in a slot the previous row vacated; rows
                # whose position is unchanged trail and cannot collide.
                ordered_pool = [*positioned, *sibling_movers]
                # A non-reorder batch has no plan, so its positions were not
                # loaded above. The corrector can still move rows in place; on
                # the rare batch that does, read the chain once so the graph
                # sees who currently occupies each target. Healthy streaming
                # batches never take this read.
                if stored_order is None and (
                    sibling_movers
                    or any(
                        (current := current_by_id.get(item.id)) is not None
                        and current.orderSeq != item.orderSeq
                        for item in positioned
                    )
                ):
                    stored_order = dict(
                        await self.timeline.order_entries(session_id)
                    )
                publication_order = (
                    chain_publication_order(
                        stored_order=list(stored_order.items()),
                        planned_order={
                            item.id: item.orderSeq for item in ordered_pool
                        },
                        published_ids=[item.id for item in ordered_pool],
                    )
                    if stored_order is not None
                    else []
                )
                by_id = {item.id: item for item in ordered_pool}
                ordered_ids = [
                    item_id
                    for item_id in publication_order
                    if item_id in by_id
                ]
                ordered = set(ordered_ids)
                ordered_ids.extend(
                    item.id for item in ordered_pool if item.id not in ordered
                )
                # One reservation for the whole trail: the publisher emits
                # one frame per item ordered by updatedSeq, so this range is
                # what makes the publication order real on the wire.
                first_updated_seq = await self._reserve_session_revisions(
                    conn,
                    session_id,
                    count=len(ordered_ids),
                    mark_read=mark_read_on_change,
                )
                for offset, item_id in enumerate(ordered_ids):
                    changed_items.append(
                        by_id[item_id].model_copy(
                            update={"updatedSeq": first_updated_seq + offset}
                        )
                    )
                await self.timeline.upsert_many(conn, changed_items)
                if converged_deletions:
                    # A removal always advances the session revision so the
                    # deletion is delivered — the prune precedent, mark_read=
                    # False because removing a duplicate row is not content the
                    # user has seen. Unconditional (not only the pure heal): a
                    # flush that removes a twin *and* carries changed rows must
                    # still move ``nextSeq`` past ``published_through`` or the
                    # publisher skips the envelope and the deletion is lost.
                    await self._bump_session(conn, session_id, mark_read=False)
                if prune_orphan_agent_calls:
                    await self._prune_orphan_agent_call_rows(
                        conn,
                        session_id=session_id,
                        covered_by_id=incoming_by_id,
                    )
        return TimelineBatchWriteResult(
            items=tuple(changed_items),
            changed=True,
            deleted=tuple(sorted(converged_deletions)),
        )

    async def _prune_orphan_agent_call_rows(
        self,
        conn: AsyncConnection,
        *,
        session_id: str,
        covered_by_id: Mapping[str, TimelineItemIn],
    ) -> list[str]:
        """Delete agent-call cards a full-history rebuild no longer covers.

        A rebuild republishes every card the engine still knows, so an
        agent-call row outside that set can only be a leftover of an older
        projection generation that minted ids the current one will never emit
        again (the restart-race alias twins). A leftover is pruned only when
        every task it names is covered by the batch itself: a rebuild window
        that starts after a compaction cannot reach pre-compaction cards, and
        those must keep their rows even though the batch does not cover them.
        Non-agent-call rows are never touched here — other item kinds have
        producers outside the projection (queued client messages, local
        snapshots) that a history rebuild does not speak for.

        Runs inside the caller's transaction under the session timeline lock,
        so the rows it sees are exactly the rows inside the session fence.
        """

        covered_item_ids = set(covered_by_id)
        covered_task_ids: set[str] = set()
        for item in covered_by_id.values():
            covered_task_ids.update(_agent_call_task_ids(item.content))
        if not covered_task_ids:
            return []
        row = (
            await conn.execute(
                select(sessions_t.c.seq).where(sessions_t.c.id == session_id)
            )
        ).first()
        if row is None:
            raise KeyError(session_id)
        fence = int(row[0])
        rows = (
            await conn.execute(
                select(
                    timeline_items_t.c.id,
                    timeline_items_t.c.updated_seq,
                    timeline_items_t.c.payload_json,
                ).where(
                    timeline_items_t.c.session_id == session_id,
                    timeline_items_t.c.type == "tool",
                )
            )
        ).all()
        doomed: list[str] = []
        for item_id, updated_seq, payload_json in rows:
            if item_id in covered_item_ids or int(updated_seq) > fence:
                continue
            tasks = _stored_agent_call_task_ids(payload_json)
            if not tasks or not tasks <= covered_task_ids:
                continue
            doomed.append(item_id)
        if not doomed:
            return []
        await self.timeline.delete_items(conn, session_id, set(doomed))
        logger.info(
            "Timeline rebuild pruned orphan agent cards session_id={} pruned={}",
            session_id,
            sorted(doomed),
        )
        return sorted(doomed)

    async def stale_running_tool_candidates(
        self,
        *,
        older_than: datetime,
        limit: int,
    ) -> list[tuple[str, str]]:
        """Probe for age-bounded residue: ``running`` tool rows past the bound.

        Only ``type='tool' AND status='running'`` rows are ever candidates: a
        queued message may legitimately sit ``pending`` across days and a hung
        approval may legitimately wait in ``waiting_approval``, so an age bound
        cannot tell those apart from dead residue. When source files vanish
        entirely (a wiped /tmp workspace, a rotated transcript) no connector
        rebuild can reach such a row again, so the server janitor is the only
        floor that will ever close it (``close_stale_running_tool_items``).

        The result is a probe, not a verdict: the age is only proven in
        Python over parsed timestamps (see ``_timestamp_is_older_than``), the
        SQL bound stays a deliberately generous lexical superset, and every
        guard is re-checked inside the close. Ordering by ``item_time`` walks
        the lexically oldest spellings first, so a capped sweep drains the
        stalest residue before the cap can matter.
        """

        probe_bound = _stale_probe_bound(older_than)
        async with self._engine.connect() as conn:
            rows = (
                await conn.execute(
                    select(
                        timeline_items_t.c.session_id,
                        timeline_items_t.c.id,
                        timeline_items_t.c.item_time,
                    )
                    .where(
                        timeline_items_t.c.type == "tool",
                        timeline_items_t.c.status == "running",
                        timeline_items_t.c.item_time.is_not(None),
                        timeline_items_t.c.item_time < probe_bound,
                    )
                    .order_by(timeline_items_t.c.item_time, timeline_items_t.c.id)
                    .limit(limit)
                )
            ).all()
        return [
            (session_id, item_id)
            for session_id, item_id, item_time in rows
            if _timestamp_is_older_than(item_time, older_than)
        ]

    @session_revision_fenced
    async def close_stale_running_tool_items(
        self,
        *,
        session_id: str,
        item_ids: list[str],
        older_than: datetime,
        closed_by_evidence: str,
    ) -> TimelineBatchWriteResult:
        """Close age-bounded residue rows without deleting them.

        Guards, all re-checked here under the session timeline lock and the
        caller's revision fence (the probe only narrows the set):

        - the row is still ``type='tool' AND status='running'`` and its stored
          item time is older than ``older_than`` (a queued message in
          ``pending`` or an approval in ``waiting_approval`` is never touched
          whatever its age);
        - the row has settled: ``updated_seq`` at or below the session fence
          (a higher value is an in-flight buffered write);
        - the session has no ``session_active_runs`` row — something is
          running there right now;
        - the session is fully silent: ``last_activity_at`` is missing or old
          and ``updated_at`` is old. A connector observation refreshes
          ``source_observed_at``/``source_state_at`` but neither of these, so
          a session that is still being talked about by its connector keeps
          its rows even when they look old.

        Both silence columns are read, and this writer must leave both alone:
        the revision bump below passes ``touch_updated_at=False`` precisely
        because this method is the one writer that must not count as the
        session being talked about. A janitor that stamped ``updated_at``
        with its own clock re-armed every session it healed, so any sweep
        that covered only part of a session (the candidate probe is capped
        and global) left the remainder ``running`` with nothing left to close
        it until the whole 48h bound elapsed a second time.

        Closing never deletes: ``status`` becomes ``interrupted`` (a legal
        terminal value), the embedded payload status follows, the content
        gains ``closedByEvidence``, and the state hash is recomputed with the
        canonical item-state formula — so a later Runtime push of the old
        state reads as a change and supersedes this row through the ordinary
        higher-``updated_seq`` upsert guard. The revision bump copies the
        prune precedent (``mark_read=False``): a closure is not content the
        user has now seen, so it must never consume the unread badge.

        The return type is the prune precedent's ``TimelineBatchWriteResult``
        so the revision publishes the closed rows: a bare id list reaches
        ``publish_revision_result`` as an unknown result and yields a
        session-only envelope with no items and no refetch flag, which moves
        every client's cursor past the closure without ever telling them the
        row changed.
        """

        closed: list[TimelineItem] = []
        async with self._timeline_lock(session_id), self._engine.begin() as conn:
            session_row = (
                await conn.execute(
                    select(
                        sessions_t.c.seq,
                        sessions_t.c.last_activity_at,
                        sessions_t.c.updated_at,
                    )
                    .where(sessions_t.c.id == session_id)
                    .with_for_update()
                )
            ).first()
            if session_row is None:
                raise KeyError(session_id)
            if not _timestamp_is_older_than(
                session_row.last_activity_at,
                older_than,
                allow_missing=True,
            ):
                return _JANITOR_NO_CHANGE
            if not _timestamp_is_older_than(session_row.updated_at, older_than):
                return _JANITOR_NO_CHANGE
            active_run = (
                await conn.execute(
                    select(active_runs_t.c.session_id).where(
                        active_runs_t.c.session_id == session_id
                    )
                )
            ).first()
            if active_run is not None:
                return _JANITOR_NO_CHANGE
            fence = int(session_row.seq)
            rows = (
                await conn.execute(
                    select(
                        timeline_items_t.c.id,
                        timeline_items_t.c.type,
                        timeline_items_t.c.status,
                        timeline_items_t.c.item_time,
                        timeline_items_t.c.updated_seq,
                        timeline_items_t.c.payload_json,
                    ).where(
                        timeline_items_t.c.session_id == session_id,
                        timeline_items_t.c.id.in_(item_ids),
                    )
                )
            ).all()
            doomed = [
                TimelineItem.model_validate_json(payload_json)
                for (
                    _item_id,
                    item_type,
                    status,
                    item_time,
                    updated_seq,
                    payload_json,
                ) in rows
                if item_type == "tool"
                and status == "running"
                and int(updated_seq) <= fence
                and _timestamp_is_older_than(item_time, older_than)
            ]
            if not doomed:
                return _JANITOR_NO_CHANGE
            closed = await self._close_running_items_locked(
                conn,
                session_id=session_id,
                doomed=doomed,
                closed_by_evidence=closed_by_evidence,
            )
        if closed:
            logger.info(
                "Timeline age janitor closed stale tool rows session_id={} closed={}",
                session_id,
                sorted(item.id for item in closed),
            )
        return TimelineBatchWriteResult(items=tuple(closed), changed=True)

    async def _close_running_items_locked(
        self,
        conn: AsyncConnection,
        *,
        session_id: str,
        doomed: list[TimelineItem],
        closed_by_evidence: str,
    ) -> list[TimelineItem]:
        """Rewrite already-vetted ``running`` residue rows to ``interrupted``.

        The caller owns the session lock, the transaction, and every guard
        that decides *which* rows are doomed; this helper only performs the
        shared write shape (one reserved revision per row, payload status,
        ``closedByEvidence``, canonical state hash, ``revision + 1``) so the
        age-bounded janitor and the restart reconciliation cannot drift apart.
        """

        if not doomed:
            return []
        first_seq = await self._reserve_session_revisions(
            conn,
            session_id,
            count=len(doomed),
            touch_updated_at=False,
        )
        closed: list[TimelineItem] = []
        for index, existing in enumerate(sorted(doomed, key=lambda item: item.id)):
            content = existing.content
            if isinstance(content, Mapping):
                content = {**content, "closedByEvidence": closed_by_evidence}
            closed.append(
                existing.model_copy(
                    update={
                        "status": "interrupted",
                        "content": content,
                        "contentHash": timeline_item_content_hash(
                            item_type=existing.type,
                            status="interrupted",
                            role=existing.role,
                            content=content,
                        ),
                        "revision": existing.revision + 1,
                        "updatedSeq": first_seq + index,
                        # The row keeps its own time. A maintenance closure is
                        # not activity: stamping ``now`` moved ``item_time``
                        # forward and pulled a settled session to the top of
                        # the sidebar on every janitor tick (2026-11-09). The
                        # status change still reaches clients through
                        # ``updated_seq``.
                    }
                )
            )
        await self.timeline.upsert_many(conn, closed)
        return closed

    @session_revision_fenced
    async def close_running_residue_items(
        self,
        *,
        session_id: str,
        closed_by_evidence: str,
        allow_active_run: bool = False,
    ) -> TimelineBatchWriteResult:
        """Close every ``running`` tool/system row on external evidence.

        Unlike ``close_stale_running_tool_items`` this has no age bound: the
        caller has already proven (by asking the connector that owns the
        session) that no turn is running there, so a freshly stranded row is
        exactly what it must heal. The remaining guards stay:

        - the row is still ``status='running'`` and its type is ``tool`` or
          ``system`` — queued messages, approvals and message rows are never
          touched;
        - the row has settled: ``updated_seq`` at or below the session fence
          (a higher value is an in-flight buffered write);
        - the session has no ``session_active_runs`` row, re-checked here
          under the timeline lock because a turn may have started between the
          caller's probe and this write. ``allow_active_run`` is the one
          override: a websocket disconnect is itself the evidence that the
          connector stopped, and a live connector that was only blipped
          revives the rows through the ordinary revision bump when it
          re-publishes them (2026-11-10).

        Guard *failure* is silence (``_JANITOR_NO_CHANGE``): the caller's
        evidence is only a hint until re-validated inside the fence. The
        write shape is shared with the age janitor
        (``_close_running_items_locked``), including
        ``touch_updated_at=False`` and ``mark_read=False``.
        """

        closed: list[TimelineItem] = []
        async with self._timeline_lock(session_id), self._engine.begin() as conn:
            session_row = (
                await conn.execute(
                    select(sessions_t.c.seq)
                    .where(sessions_t.c.id == session_id)
                    .with_for_update()
                )
            ).first()
            if session_row is None:
                raise KeyError(session_id)
            active_run = (
                await conn.execute(
                    select(active_runs_t.c.session_id).where(
                        active_runs_t.c.session_id == session_id
                    )
                )
            ).first()
            if active_run is not None and not allow_active_run:
                return _JANITOR_NO_CHANGE
            fence = int(session_row.seq)
            rows = (
                await conn.execute(
                    select(
                        timeline_items_t.c.id,
                        timeline_items_t.c.updated_seq,
                        timeline_items_t.c.payload_json,
                    ).where(
                        timeline_items_t.c.session_id == session_id,
                        timeline_items_t.c.type.in_(("tool", "system")),
                        timeline_items_t.c.status == "running",
                    )
                )
            ).all()
            doomed = [
                TimelineItem.model_validate_json(payload_json)
                for _item_id, updated_seq, payload_json in rows
                if int(updated_seq) <= fence
            ]
            if not doomed:
                return _JANITOR_NO_CHANGE
            closed = await self._close_running_items_locked(
                conn,
                session_id=session_id,
                doomed=doomed,
                closed_by_evidence=closed_by_evidence,
            )
        if closed:
            logger.info(
                "Timeline restart reconcile closed running residue rows "
                "session_id={} closed={}",
                session_id,
                sorted(item.id for item in closed),
            )
        return TimelineBatchWriteResult(items=tuple(closed), changed=True)

    @session_revision_fenced
    async def replace_timeline_snapshot(
        self,
        *,
        session_id: str,
        items: list[TimelineItemIn],
        source_observed_at: str | None = None,
        mark_read_on_change: bool = False,
    ) -> TimelineBatchWriteResult:
        """Replace a timeline from a complete Runtime-owned snapshot."""

        async with self._timeline_lock(session_id):
            # Converge duplicate live/history message ids onto the canonical
            # (first-written) id before any id-keyed math. A rebuild that derives
            # a fresh id for a message already stored under a live id must land
            # on that live id, not mint a twin the snapshot diff would then
            # treat as a brand-new row.
            async with self._engine.connect() as conn:
                items, converged_deletions = await self._converge_message_identities(
                    conn,
                    session_id,
                    items,
                )
            incoming_by_id = latest_timeline_items_by_id(items)
            current_items = await self.timeline.read(session_id)
            current_by_id = {item.id: item for item in current_items}
            # A snapshot whose rows cannot declare the absolute content index
            # must not strip the stored one (pp 2026-11-19).
            incoming_by_id = {
                item_id: _preserve_content_block_index(
                    current_by_id.get(item_id), item
                )
                for item_id, item in incoming_by_id.items()
            }
            if timeline_snapshot_is_unchanged(current_by_id, incoming_by_id):
                async with self._engine.begin() as conn:
                    await update_source_observed_at(
                        conn,
                        session_id=session_id,
                        source_observed_at=source_observed_at,
                    )
                    if converged_deletions:
                        # The snapshot's content matches, but it still healed a
                        # duplicate twin: remove it and advance the session so a
                        # refetch reaches clients that hold the stale id.
                        await self.timeline.delete_items(
                            conn, session_id, converged_deletions
                        )
                        await self._bump_session(conn, session_id, mark_read=False)
                return TimelineBatchWriteResult(
                    items=tuple(current_items),
                    changed=False,
                    deleted=tuple(sorted(converged_deletions)),
                )

            now = utc_now()
            async with self._engine.begin() as conn:
                await update_source_observed_at(
                    conn,
                    session_id=session_id,
                    source_observed_at=source_observed_at,
                )
                updated_seq = await self._bump_session(
                    conn,
                    session_id,
                    mark_read=mark_read_on_change,
                )
                await conn.execute(
                    update(sessions_t)
                    .where(sessions_t.c.id == session_id)
                    .values(timeline_reset_seq=updated_seq)
                )
                if converged_deletions:
                    # A live/history twin is collapsed onto the canonical id
                    # before the diff; delete the now-unreferenced rows in this
                    # transaction (the snapshot already bumped the session, so
                    # no extra revision is needed to publish the removal).
                    await self.timeline.delete_items(
                        conn, session_id, converged_deletions
                    )
                normalized = [
                    timeline_item_from_snapshot(
                        item=item,
                        existing=current_by_id.get(item.id),
                        updated_seq=updated_seq,
                        now=now,
                    )
                    for item in incoming_by_id.values()
                ]
                # A complete snapshot replaces every row, so the intra-message
                # invariant must hold across the snapshot itself: the Runtime's
                # own orderSeq can place a message's reasoning after its body.
                # The repair is purely in-memory — the snapshot's own slot set
                # is the only collision domain (no stored row survives it).
                await self._apply_intra_message_order_to_snapshot(
                    conn,
                    session_id,
                    normalized,
                )
                # ``timeline_item_from_snapshot`` returns the stored row itself
                # for unchanged items, so only rebuilt rows need a write.
                # Rewriting the whole session (delete-all + insert-all) turned
                # every reconnect into a full table rewrite and left the table
                # heavily bloated.
                await self.timeline.upsert_many(
                    conn,
                    [
                        item
                        for item in normalized
                        if current_by_id.get(item.id) is not item
                    ],
                )
                await self.timeline.delete_items(
                    conn,
                    session_id,
                    set(current_by_id) - set(incoming_by_id),
                )
        # A snapshot replacement removes any stored row the snapshot omits; the
        # converged twins are already excluded from ``incoming_by_id`` above, so
        # report them as deletions the publisher can express.
        return TimelineBatchWriteResult(
            items=tuple(normalized),
            changed=True,
            deleted=tuple(
                sorted(
                    (set(current_by_id) - set(incoming_by_id)) | converged_deletions
                )
            ),
        )

    @session_revision_fenced
    async def upsert_timeline_item(
        self,
        *,
        session_id: str,
        item: TimelineItemIn,
        source_observed_at: str | None = None,
        mark_read_on_change: bool = False,
    ) -> TimelineItemWriteResult:
        """Apply one Runtime-owned item by stable ID without scanning history."""

        async with self._timeline_lock(session_id):
            now = utc_now()
            # Converge a duplicate live/history message id onto the canonical
            # (first-written) id before any id-keyed math: this writer's whole
            # contract is "one item by stable id", so converging here is what
            # keeps the two connector paths from persisting two twin rows.
            async with self._engine.connect() as conn:
                converged, converged_deletions = await self._converge_message_identities(
                    conn,
                    session_id,
                    [item],
                )
            item = converged[0]
            existing = await self.timeline.read_one(session_id, item.id)
            # A live rewrite that cannot declare the absolute content index
            # must not strip the stored one (see
            # `_preserve_content_block_index`).
            item = _preserve_content_block_index(existing, item)
            unchanged = existing is not None and timeline_item_state_is_unchanged(
                existing, item
            )
            if unchanged and source_observed_at is None and not converged_deletions:
                return TimelineItemWriteResult(item=existing, changed=False)
            async with self._engine.begin() as conn:
                await update_source_observed_at(
                    conn,
                    session_id=session_id,
                    source_observed_at=source_observed_at,
                )
                if converged_deletions:
                    # Remove the converged twin BEFORE the order pass, so a row
                    # about to disappear is never counted as a second body row
                    # of the group (which would move it and waste a revision).
                    await self.timeline.delete_items(
                        conn, session_id, converged_deletions
                    )
                if unchanged:
                    result = existing
                    if converged_deletions:
                        # Pure heal: the canonical row already holds this state,
                        # but a duplicate twin is being removed with no write of
                        # its own. Advance the session so the deletion is
                        # delivered (a refetch reaches clients holding the
                        # stale id); the removal is not content the user has
                        # now seen, so it never consumes the unread badge.
                        await self._bump_session(conn, session_id, mark_read=False)
                else:
                    updated_seq = await self._bump_session(
                        conn,
                        session_id,
                        mark_read=mark_read_on_change,
                    )
                    placement_movers: list[TimelineItem] = []
                    group_cache: dict[str, list[_IntraMessageGroupRow]] = {}
                    if existing is None:
                        max_order_seq = await self._max_timeline_order_seq(
                            conn, session_id
                        )
                        order_seq = max_order_seq + 1
                        if _live_item_may_join_group(item):
                            placement = await self._plan_live_sibling_order(
                                conn,
                                session_id,
                                item,
                                provisional_order=order_seq,
                                max_order_seq=max_order_seq,
                                group_cache=group_cache,
                            )
                            if placement is not None:
                                order_seq, mover_orders = placement
                                if mover_orders:
                                    movers = await self.timeline.read_many(
                                        session_id, set(mover_orders)
                                    )
                                    placement_movers = [
                                        mover.model_copy(
                                            update={
                                                "orderSeq": mover_orders[mover.id]
                                            }
                                        )
                                        for mover in movers
                                    ]
                    else:
                        order_seq = existing.orderSeq
                    # Write the placement's movers before the RBT pass: the
                    # incoming row can take a slot a sibling still holds on
                    # disk, and the corrector must see the final numbers rather
                    # than a transient collision.
                    if placement_movers:
                        first_placement_seq = (
                            await self._reserve_session_revisions(
                                conn,
                                session_id,
                                count=len(placement_movers),
                                mark_read=False,
                                touch_updated_at=False,
                            )
                        )
                        placement_movers = [
                            mover.model_copy(
                                update={
                                    "updatedSeq": first_placement_seq + index
                                }
                            )
                            for index, mover in enumerate(placement_movers)
                        ]
                        await self.timeline.upsert_many(conn, placement_movers)
                        placement_movers = []
                        # Cached group rows carry the pre-move order_seq.
                        group_cache.clear()
                    order_seq, sibling_movers = (
                        await self._apply_intra_message_order(
                            conn,
                            session_id,
                            item,
                            order_seq,
                            preloaded_rows=group_cache.get(
                                _intra_message_input_group_key(item)
                            ),
                        )
                    )
                    if sibling_movers:
                        # A moved sibling's order change is real content the
                        # client must see: without a fresh updated_seq the
                        # incremental stream (list_since) would not deliver
                        # the move, and an online client would keep rendering
                        # the broken order until the next full snapshot.
                        first_mover_seq = await self._reserve_session_revisions(
                            conn,
                            session_id,
                            count=len(sibling_movers),
                            mark_read=False,
                            touch_updated_at=False,
                        )
                        for index, mover in enumerate(sibling_movers):
                            sibling_movers[index] = mover.model_copy(
                                update={"updatedSeq": first_mover_seq + index}
                            )
                        await self.timeline.upsert_many(conn, sibling_movers)
                    result = timeline_item_from_runtime_input(
                        item,
                        updated_seq=updated_seq,
                        now=now,
                        existing=existing,
                        order_seq=order_seq,
                        revision=next_timeline_item_revision(item, existing),
                        # A live frame declares no time, so this is where the
                        # row's activity stamp comes from: an active row keeps
                        # advancing it (the client times thinking/agent cards
                        # with it), a settled rewrite keeps the stored one.
                        fallback_updated_at=stored_time_for_live_rewrite(
                            item, existing
                        ),
                    )
                    await self.timeline.upsert_one(conn, result)
        return TimelineItemWriteResult(
            item=result,
            changed=not unchanged,
            deleted=tuple(sorted(converged_deletions)),
        )

    async def list_timeline_since(
        self,
        *,
        session_id: str,
        after_seq: int,
        limit: int,
    ) -> tuple[list[TimelineItem], bool]:
        return await self.timeline.list_since(
            session_id,
            after_seq=after_seq,
            limit=limit,
        )

    async def get_timeline_reset_seq(self, session_id: str) -> int:
        async with self._engine.connect() as conn:
            row = (
                await conn.execute(
                    select(sessions_t.c.timeline_reset_seq).where(
                        sessions_t.c.id == session_id
                    )
                )
            ).first()
        if row is None:
            raise KeyError(session_id)
        return int(row.timeline_reset_seq or 0)

    async def list_timeline_latest(
        self,
        *,
        session_id: str,
        limit: int,
        main_only: bool = False,
    ) -> tuple[list[TimelineItem], bool]:
        return await self.timeline.list_latest(
            session_id, limit=limit, main_only=main_only
        )

    async def list_timeline_file_changes(
        self,
        *,
        session_id: str,
        limit: int,
    ) -> tuple[list[TimelineItem], bool]:
        return await self.timeline.list_file_changes(session_id, limit=limit)

    async def list_timeline_before_order_seq(
        self,
        *,
        session_id: str,
        before_order_seq: int,
        limit: int,
        main_only: bool = False,
    ) -> tuple[list[TimelineItem], bool]:
        return await self.timeline.list_before_order_seq(
            session_id,
            before_order_seq=before_order_seq,
            limit=limit,
            main_only=main_only,
        )

    async def list_timeline_deferred_window(
        self,
        *,
        session_id: str,
        limit: int,
        before_order_seq: int | None = None,
        span_rows: int = DEFERRED_WINDOW_MAX_ROWS,
        anchor_scan_rows: int = DEFERRED_ANCHOR_SCAN_ROWS,
        stub_threshold_bytes: int = DEFERRED_STUB_THRESHOLD_BYTES,
    ) -> tuple[list[TimelineItem], bool, bool]:
        """The opt-in activity-aware timeline window (see the store reader)."""

        return await self.timeline.list_deferred_window(
            session_id,
            limit=limit,
            before_order_seq=before_order_seq,
            span_rows=span_rows,
            anchor_scan_rows=anchor_scan_rows,
            stub_threshold_bytes=stub_threshold_bytes,
        )

    async def list_timeline_turn_page(
        self,
        *,
        session_id: str,
        turns: int,
        before_order_seq: int | None = None,
        max_rows: int | None = None,
    ) -> TurnPage:
        """The opt-in turn-aligned timeline page (see the store reader)."""

        return await self.timeline.list_turn_page(
            session_id,
            turns=turns,
            before_order_seq=before_order_seq,
            max_rows=max_rows,
        )

    async def read_timeline_item(
        self,
        *,
        session_id: str,
        item_id: str,
    ) -> TimelineItem | None:
        """One stored row by stable id, always with its complete payload."""

        return await self.timeline.read_one(session_id, item_id)

    async def list_agent_children(
        self,
        *,
        session_id: str,
        parent_item_id: str,
        before_order_seq: int | None = None,
        limit: int,
    ) -> tuple[list[TimelineItem], bool]:
        """One page of the child rows emitted inside one Agent card."""

        return await self.timeline.list_children(
            session_id,
            parent_item_id=parent_item_id,
            before_order_seq=before_order_seq,
            limit=limit,
        )

    async def list_active_agent_cards(
        self,
        *,
        session_id: str,
        limit: int = 20,
    ) -> list[TimelineItem]:
        """The session's non-terminal Agent cards for the snapshot payload."""

        return await self.timeline.list_active_agent_cards(
            session_id,
            limit=limit,
        )

    @session_revision_fenced
    async def record_session_turn_end(
        self,
        *,
        session_id: str,
        turn_id: str | None = None,
        source_observed_at: str | None = None,
        mark_read_on_change: bool = False,
    ) -> SessionView:
        async with self._timeline_lock(session_id), self._engine.begin() as conn:
            await update_source_observed_at(
                conn,
                session_id=session_id,
                source_observed_at=source_observed_at,
            )
            updated_seq = await self._bump_session(
                conn,
                session_id,
                mark_read=mark_read_on_change,
            )
            values: dict[str, object] = {"latest_turn_end_seq": updated_seq}
            # A turn-ended notification without an id (an old connector, or a
            # Runtime that does not declare one) must not clear the last id.
            if turn_id is not None:
                values["latest_turn_id"] = turn_id
            await conn.execute(
                update(sessions_t)
                .where(sessions_t.c.id == session_id)
                .values(**values)
            )
        return await self.get_session(session_id)

    @session_revision_fenced
    async def record_session_latest_turn_id(
        self,
        *,
        session_id: str,
        turn_id: str,
        base_turn_id: str | None = None,
        allow_rebased: bool = False,
    ) -> SessionView:
        """Persist a history sync's last ended turn id.

        The live ``session.turnEnded`` path writes the same column; this method
        exists for the settle/history sync, which is the authority after a
        restart or a scheduled turn whose live id was re-keyed by the rebuild.
        It deliberately does not touch ``latest_turn_end_seq``, unread or usage:
        those are live turn-end facts, and a history pass must not fabricate
        them.

        A sync may only replace a different, already-recorded id when it proves
        it is *the same turn*: ``base_turn_id`` is the live id of the settle
        that triggered it, and a matching stored id means a scheduled turn was
        re-keyed (provisional -> transcript deterministic). A full-chain rebase
        after a connector restart is authoritative by construction. Any other
        differing id is an older turn arriving late; replacing a newer live id
        would suppress that turn's footer until the next settle.

        The revision fence is the same one ``record_session_turn_end`` uses:
        it publishes the session through the write buffer and advances its
        published head. Bumping outside that fence left the head behind and the
        next fenced operation re-sent a ``refetch`` session frame. The
        decorator also skips the publish when the id did not change (the
        before/after SessionView carries the same updatedSeq).
        """

        async with self._timeline_lock(session_id), self._engine.begin() as conn:
            row = (
                await conn.execute(
                    select(sessions_t.c.latest_turn_id).where(
                        sessions_t.c.id == session_id
                    )
                )
            ).first()
            if row is None:
                raise KeyError(session_id)
            stored = row.latest_turn_id
            if (
                stored is not None
                and stored != turn_id
                and base_turn_id != stored
                # A rebased full-chain rebuild has no base and may replace a
                # stale value. A rebased sync that *does* name a base is not
                # proof of the same turn: the base must still match what the
                # Server stored, or a stale/early read could overwrite a
                # newer live id.
                and not (allow_rebased and base_turn_id is None)
            ):
                # A stale sync is expected in a race and must not replace the
                # newer live id. Log the four facts that decide it: without
                # them a missing footer cannot be told from a Server bug.
                logger.info(
                    "session latest turn id rejected session_id={} stored={} "
                    "incoming={} base={} rebased={}",
                    session_id,
                    stored,
                    turn_id,
                    base_turn_id,
                    allow_rebased,
                )
                return await self.get_session(session_id)
            if stored != turn_id:
                await self._bump_session(conn, session_id, mark_read=False)
                await conn.execute(
                    update(sessions_t)
                    .where(sessions_t.c.id == session_id)
                    .values(latest_turn_id=turn_id)
                )
        return await self.get_session(session_id)

    @asynccontextmanager
    async def timeline_writer_lock(self, session_id: str) -> AsyncIterator[None]:
        async with self._timeline_lock(session_id):
            yield

    async def _update_source_observed_at(
        self,
        *,
        session_id: str,
        source_observed_at: str | None,
    ) -> None:
        if source_observed_at is None:
            return
        async with self._engine.begin() as conn:
            await update_source_observed_at(
                conn,
                session_id=session_id,
                source_observed_at=source_observed_at,
            )

    async def _bump_session(
        self,
        conn: AsyncConnection,
        session_id: str,
        *,
        mark_read: bool = False,
        touch_updated_at: bool = True,
    ) -> int:
        return await self._reserve_session_revisions(
            conn,
            session_id,
            count=1,
            mark_read=mark_read,
            touch_updated_at=touch_updated_at,
        )

    async def _reserve_session_revisions(
        self,
        conn: AsyncConnection,
        session_id: str,
        *,
        count: int,
        mark_read: bool = False,
        touch_updated_at: bool = True,
    ) -> int:
        """Reserve a consecutive revision range with one session update.

        ``touch_updated_at=False`` keeps ``sessions.updated_at`` where it was.
        That column is the "this session was written" activity signal the
        age janitor's silence guard reads, so a maintenance writer that only
        records its own repair must not refresh it — otherwise the janitor
        re-arms every session it just healed and a sweep that covers only part
        of a session strands the rest until the bound elapses a second time.
        """

        if count <= 0:
            raise ValueError("timeline revision count must be positive")
        current = (
            await conn.execute(
                select(
                    sessions_t.c.seq,
                    sessions_t.c.seq_allocated_high,
                )
                .where(sessions_t.c.id == session_id)
                .with_for_update()
            )
        ).first()
        if current is None:
            raise KeyError(session_id)
        current_seq = int(current.seq)
        expected_high = int(current.seq_allocated_high)
        allocated_floor = max(current_seq, expected_high)
        if allocated_floor > PROTOCOL_MAX_REVISION - count:
            raise OverflowError("session revision exceeds the protocol limit")

        # Retire the active Redis lease only after this transaction owns the
        # session row. If the Redis lock is replaced before sealing, the guard
        # fails and this transaction cannot publish a stale durable revision.
        # If replacement happens after sealing, the next allocator must wait on
        # this row before it can lease a higher range.
        await self.seal_session_revision_range(session_id, allocated_floor)
        next_seq = allocated_floor + count
        values: dict[str, Any] = {
            "seq": next_seq,
            "updated_seq": next_seq,
            "seq_allocated_high": next_seq,
        }
        if touch_updated_at:
            values["updated_at"] = utc_now()
        if mark_read:
            values["last_read_seq"] = case(
                (
                    sessions_t.c.latest_turn_end_seq <= sessions_t.c.last_read_seq,
                    next_seq,
                ),
                else_=sessions_t.c.last_read_seq,
            )
        row = (
            await conn.execute(
                update(sessions_t)
                .where(
                    sessions_t.c.id == session_id,
                    sessions_t.c.seq_allocated_high == expected_high,
                )
                .values(**values)
                .returning(sessions_t.c.seq)
            )
        ).first()
        if row is None:
            raise RuntimeError("session revision allocation fence changed")
        return int(row.seq) - count + 1

    def _session_write_fence(self, session_id: str) -> AsyncIterator[None]:
        """The outer per-session revision fence a rewriter must hold.

        Returns the bound coordinator fence when a ``TimelineWriteBuffer`` has
        installed one (production, and every test that builds a buffer): that
        fence flushes the session's pending buffered projection and owns the
        Redis range lock ``seal_session_revision_range`` requires, so the caller
        must take it BEFORE the per-session Timeline/DB lock. A bare ``Store``
        with no buffer bound (some unit tests and tools) has no fence, so this
        degrades to a no-op context manager rather than changing that behavior.
        """

        return self.session_revision_fence(session_id)

    async def _publish_session_revision_result(
        self,
        session_id: str,
        *,
        operation: str,
        result: Any,
    ) -> None:
        """Publish a maintenance write through the buffer's ordered publisher.

        This runs while the caller still holds the session fence, exactly like
        ``session_revision_fenced``: the deferred-drain publishes any envelope
        the write staged, so a maintenance deletion or move reaches subscribed
        clients instead of relying on an unrelated later flush. A bare ``Store``
        with no publisher bound is a no-op.
        """

        await self.publish_session_revision_result(
            session_id,
            operation=operation,
            result=result,
        )

    async def _max_timeline_order_seq(
        self,
        conn: AsyncConnection,
        session_id: str,
    ) -> int:
        row = (
            await conn.execute(
                select(func.max(timeline_items_t.c.order_seq)).where(
                    timeline_items_t.c.session_id == session_id
                )
            )
        ).first()
        return int(row[0] or 0) if row is not None else 0

    async def _live_order_seq_for_upsert(
        self,
        conn: AsyncConnection,
        session_id: str,
        existing: TimelineItem | None,
    ) -> int:
        if existing is not None:
            return existing.orderSeq
        return await self._max_timeline_order_seq(conn, session_id) + 1

    async def _converge_message_identities(
        self,
        conn: AsyncConnection,
        session_id: str,
        items: list[TimelineItem],
    ) -> tuple[list[TimelineItem], set[str]]:
        """Collapse a message's duplicate live/history ids onto one row id.

        One logical assistant message can be written by two connector paths —
        the live stream and a later history rebuild — that derive DIFFERENT
        stable item ids but record the SAME ``source.itemId`` (the native
        message id). The table's PK is ``(session_id, id)``, so both rows
        persist and the client renders the reply twice (production: 8 groups,
        each a ``{claude.turn.assistant, claude.history.assistant}`` pair).

        The canonical id for a ``(session_id, native_item_id)`` message key is
        the FIRST-written row — the smallest ``(updatedSeq, id)``. In production
        the live row is written first, so the canonical id is the id the client
        is already rendering; adopting it means the heal never flips a visible
        id, while the later history write updates that same row in place.

        Returns the incoming ``items`` with any non-canonical message id
        rewritten onto the canonical id (preserving the incoming content /
        order / revision — last writer wins for content), and the set of stored
        duplicate row ids (a different id for the same key) the caller deletes
        in the same transaction.

        Conservative by construction:

        - Only ``type == "message"`` rows with a non-empty ``source.itemId``
          participate. ``system`` / ``tool`` / ``artifact`` / ``marker`` rows
          are never touched: a message's reasoning blocks legitimately share a
          native id across rows and must NOT be merged into one.
        - The key is ``(source.itemId, role)`` for ``type='message'``. Role is
          part of it because two rows of different roles are definitionally
          different messages even if a Runtime ever reused one native id; a
          role-blind key could then merge a user turn into an assistant reply.
          In production a native id never spans two roles (verified: 0 groups),
          so the role term is a no-op today and pure defence.

        Idempotent and cheap: one indexed load per batch (or zero when the batch
        carries no native-id message row); a batch with no duplicate is a strict
        no-op. Returns ``items`` unchanged (same list) when nothing converges.
        """

        keys = {
            (item.source.itemId, item.role)
            for item in items
            if item.type == "message" and item.source.itemId
        }
        if not keys:
            return items, set()
        native_ids = {native_item_id for native_item_id, _ in keys}

        stored: dict[tuple[str, str | None], list[tuple[str, int]]] = {}
        for native_item_id, row_id, row_role, updated_seq in (
            await conn.execute(
                select(
                    timeline_items_t.c.native_item_id,
                    timeline_items_t.c.id,
                    timeline_items_t.c.role,
                    timeline_items_t.c.updated_seq,
                ).where(
                    timeline_items_t.c.session_id == session_id,
                    timeline_items_t.c.type == "message",
                    timeline_items_t.c.native_item_id.in_(native_ids),
                )
            )
        ).all():
            stored.setdefault((native_item_id, row_role), []).append(
                (row_id, int(updated_seq))
            )

        # Tripwire: one native id appearing under two roles means a Runtime gave
        # the same message id to a user turn and an assistant reply (or a path
        # spelled the role differently — e.g. None on one side, "assistant" on
        # the other). The role-aware key then splits and the duplicate silently
        # survives, so surface it rather than letting it stay invisible.
        roles_by_native: dict[str, set[str | None]] = {}
        for native_item_id, row_role in stored:
            roles_by_native.setdefault(native_item_id, set()).add(row_role)
        for native_item_id, roles in roles_by_native.items():
            if len(roles) > 1:
                logger.warning(
                    "timeline native item id spans multiple roles "
                    "session_id={} native_item_id={} roles={}",
                    session_id,
                    native_item_id,
                    sorted(str(role) for role in roles),
                )

        # Canonical id per key: the first-written row. Tie-break on the id so
        # the choice is deterministic when two rows share an ``updated_seq``.
        canonical = {
            key: min(rows, key=lambda row: (row[1], row[0]))[0]
            for key, rows in stored.items()
        }

        # Stored duplicates: every stored row that is not its key's canonical
        # row. Every incoming row for such a key is rewritten onto the canonical
        # id below, so no incoming write targets the non-canonical id — the
        # stored duplicate is unreachable and safe to delete in the same
        # transaction.
        duplicate_ids: set[str] = {
            row_id
            for key, rows in stored.items()
            for row_id, _ in rows
            if row_id != canonical[key]
        }

        if not canonical:
            return items, set()

        rewritten: list[TimelineItem] = []
        for item in items:
            target = (
                canonical.get((item.source.itemId, item.role))
                if item.type == "message" and item.source.itemId
                else None
            )
            if target is not None and target != item.id:
                rewritten.append(item.model_copy(update={"id": target}))
            else:
                rewritten.append(item)
        return rewritten, duplicate_ids

    async def _apply_intra_message_order(
        self,
        conn: AsyncConnection,
        session_id: str,
        item: TimelineItemIn,
        order_seq: int,
        *,
        preloaded_rows: Sequence[_IntraMessageGroupRow] | None = None,
    ) -> int:
        """Keep one message's rows in the ``RBT`` order (reasoning, body, tools).

        A message group is the set of stored rows that resolve to the same
        assistant message (``timeline_message_group_key``): the body row
        (``type == "message"``), its reasoning rows (``type == "system" and
        content.kind == "reasoning"``) and its tool rows (``type == "tool"``,
        gathered by their declared ``source.nativeMessageId``). A client
        keyset-paginates on the *stored* ``order_seq`` and renders in that
        order, so a reasoning row that lands after its body row — or a tool row
        that lands before it, or tool rows out of ``blockIndex`` order — renders
        wrong. This is a strict corrector, not a normalizer: it runs on every
        write but returns the incoming ``order_seq`` untouched and writes
        nothing unless the stored order differs from the target order — the
        99.5% fast path. Re-applying it is therefore a no-op.

        Returns the (possibly corrected) ``order_seq`` for the incoming row and
        the stored sibling rows that must be rewritten (empty when nothing
        moves). Persisting the siblings — with a fresh ``updated_seq`` each —
        is the caller's job: the caller owns the session revision allocation,
        and a sibling written with its stale ``updated_seq`` would be invisible
        to the incremental stream (``list_since``) and an online client would
        keep rendering the broken order. This is the single-row writer's
        entry point (``upsert_timeline_item``); the batch writer uses
        ``_apply_intra_message_order_batch``, because a group whose rows all
        arrive in one batch has no on-disk sibling for this query to find.
        """

        incoming = _intra_message_input_group_row(
            item, order_seq=order_seq, stored=None
        )
        group_key = _intra_message_input_group_key(item)
        if incoming is None or group_key is None:
            return order_seq, []
        group: dict[str, _IntraMessageGroupRow] = {}
        rows = (
            preloaded_rows
            if preloaded_rows is not None
            else await self._load_intra_message_group(conn, session_id, group_key)
        )
        for row in rows:
            if row.id != item.id:
                group[row.id] = row
        group[item.id] = incoming
        corrected = await self._repack_intra_message_group(
            conn,
            session_id,
            [group],
            logger_context=(session_id, group_key),
        )
        if corrected is None:
            return order_seq, []
        movers = self._intra_message_movers(corrected, [group], skip_ids={item.id})
        return corrected.get(item.id, order_seq), movers

    async def _plan_live_sibling_order(
        self,
        conn: AsyncConnection,
        session_id: str,
        item: TimelineItem | TimelineItemIn,
        *,
        provisional_order: int,
        overlay: Mapping[str, int] | None = None,
        max_order_seq: int | None = None,
        group_cache: dict[str, list[_IntraMessageGroupRow]] | None = None,
    ) -> tuple[int, dict[str, int]] | None:
        """Place a new live row inside the message it belongs to.

        The single-item writers append every new row at ``max(order_seq)+1``.
        That is right for a row of a brand-new message but wrong for a sibling
        that reaches the Server after later turns are stored: 2026-11-10, eight
        sessions held one ``tool_result`` first seen late, each appended after
        the session's final answer. The message group, not the arrival time,
        owns the position, so this computes the row's ``RBT`` predecessor and
        successor and reuses the insert-only chain plan: a free integer when
        the interval has one, else the smallest bounded renumber.

        The healthy streaming path must stay cheap. ``max_order_seq`` (the
        caller reads it once per batch) lets the common "the predecessor is the
        session's last row" case return before any placement read; the plan
        itself only reads a bounded slice above the insertion floor, falling
        back to the complete map only when that slice cannot prove where the
        block ends. ``group_cache`` is shared with the RBT corrector so a
        healthy flush loads each message group once.

        Returns ``(order_seq, mover_orders)``, or ``None`` when the row has no
        stored group or nothing is stored after its predecessor — the caller
        keeps its append.
        """

        started = time.perf_counter()
        group_key = _intra_message_input_group_key(item)
        if group_key is None:
            return None
        if group_cache is not None and group_key in group_cache:
            rows = group_cache[group_key]
        else:
            rows = await self._load_intra_message_group(
                conn, session_id, group_key
            )
            if group_cache is not None:
                group_cache[group_key] = rows
        if not rows:
            return None
        incoming = _intra_message_input_group_row(
            item, order_seq=provisional_order, stored=None
        )
        if incoming is None:
            return None
        group = {row.id: row for row in rows if row.id != item.id}
        group[item.id] = incoming
        target = _intra_message_target_order(group)
        if target is None:
            return None
        position = next(
            (index for index, row in enumerate(target) if row.id == item.id),
            None,
        )
        if position is None:
            return None
        predecessor = target[position - 1] if position > 0 else None
        successor = target[position + 1] if position + 1 < len(target) else None
        if max_order_seq is None:
            max_order_seq = await self._max_timeline_order_seq(conn, session_id)

        def effective_order(row: _IntraMessageGroupRow) -> int:
            if overlay and row.id in overlay:
                return overlay[row.id]
            return row.order_seq

        floor = effective_order(predecessor) if predecessor is not None else 0
        if successor is not None:
            successor_id = successor.id
            successor_order = effective_order(successor)
        else:
            if floor >= max_order_seq:
                # The predecessor is the session's last stored row: nothing
                # follows the new row, so appending (the caller's max+1) is
                # already correct. This is the normal streaming path.
                return None
            next_entry = await self.timeline.next_order_entry_after(
                session_id, floor
            )
            if next_entry is None:
                return None
            successor_id, successor_order = next_entry
            if overlay and successor_id in overlay:
                successor_order = overlay[successor_id]
        if successor_order <= floor:
            return None  # stored order contradicts the chain: append, never guess

        window = await self.timeline.order_entries_from(
            session_id, floor, limit=_PLACEMENT_SCAN_LIMIT
        )
        known: dict[str, int] = {row_id: order for row_id, order in window}
        if overlay:
            known.update(overlay)
        known.pop(item.id, None)
        if predecessor is not None:
            known[predecessor.id] = floor
        known[successor_id] = successor_order
        if len(window) >= _PLACEMENT_SCAN_LIMIT and _block_reaches_window_end(
            known.values(), successor_order
        ):
            # The bounded slice may hide stored rows above the block; read the
            # complete map so a dense insertion can never collide with a row
            # the window did not see.
            known = await self.timeline.order_entries(session_id)
            if overlay:
                known.update(overlay)
            known.pop(item.id, None)
            if predecessor is not None:
                known[predecessor.id] = floor
            known[successor_id] = successor_order

        batch_ids: list[str] = []
        if predecessor is not None and predecessor.id in known:
            batch_ids.append(predecessor.id)
        batch_ids.append(item.id)
        batch_ids.append(successor_id)
        plan = chain_reorder_plan_with_diagnostics(
            stored_order=list(known.items()),
            batch_ids=batch_ids,
        )
        new_order = plan.plan.get(item.id)
        if new_order is None:
            return None
        movers = {
            row_id: order_seq
            for row_id, order_seq in plan.plan.items()
            if row_id != item.id
            and row_id in known
            and known[row_id] != order_seq
        }
        if movers and _is_subagent_child(item):
            # No renumber for a sub-agent child: append (see the helper).
            return None
        if movers:
            # Observability for the "is the integer order key still enough?"
            # question (2026-11-11): a late row that lands in a dense interval
            # makes the chain plan renumber stored rows. Log only when that
            # happens, with the block's span and the placement cost, so the
            # decision to adopt a fractional index can be made from production
            # data instead of guesses. Healthy appends stay silent.
            span = max(movers.values()) - min(movers.values())
            elapsed_ms = (time.perf_counter() - started) * 1000.0
            log = logger.warning if len(movers) > _PLACEMENT_MOVER_WARN else logger.info
            log(
                "timeline live placement moved stored rows "
                "session_id={} item_id={} order_seq={} movers={} span={} elapsed_ms={:.1f}",
                session_id,
                item.id,
                new_order,
                len(movers),
                span,
                elapsed_ms,
            )
        return new_order, movers

    async def _apply_intra_message_order_batch(
        self,
        conn: AsyncConnection,
        session_id: str,
        items: list[TimelineItem],
        *,
        stored_groups: Mapping[str, Sequence[_IntraMessageGroupRow]] | None = None,
    ) -> list[TimelineItem]:
        """Enforce the invariant across one sync batch, in place on ``items``.

        Runs after the loop has computed every item's ``order_seq``: a group
        whose rows all arrive in one batch has no on-disk sibling during the
        loop, so the per-item helper cannot see it. This pass groups the
        batch's own rows by the assistant message they resolve to
        (``timeline_message_group_key`` — a body/reasoning row by its
        ``native_item_id``, a tool row by its ``nativeMessageId``; the in-batch
        value wins over any stored row of the same id), folds in on-disk
        siblings, and repacks only the groups whose invariant is broken.
        ``base`` is the loop's running high-water mark (no batch row is written
        yet, so the on-disk maximum would undercount it). Corrected in-batch
        rows are mutated on ``items``; corrected on-disk siblings are returned
        so the caller can upsert them together with ``items`` (the caller
        dedupes by id). Groups that already hold the invariant are never
        touched, so an unrelated write cannot perturb a healthy group.
        """

        batch_by_group: dict[str, dict[str, TimelineItem]] = {}
        for item in items:
            group_key = _intra_message_input_group_key(item)
            if group_key is None:
                continue
            if _intra_message_kind(item.type, item.content) is None:
                continue
            batch_by_group.setdefault(group_key, {})[item.id] = item
        if not batch_by_group:
            return []
        groups: list[dict[str, _IntraMessageGroupRow]] = []
        batch_ids: set[str] = set()
        for group_key, batch_rows in batch_by_group.items():
            group: dict[str, _IntraMessageGroupRow] = {}
            stored_rows = (
                stored_groups.get(group_key)
                if stored_groups is not None
                else None
            )
            if stored_rows is None:
                stored_rows = await self._load_intra_message_group(
                    conn, session_id, group_key
                )
            for row in stored_rows:
                if row.id in batch_rows:
                    continue  # the in-batch value supersedes the stored row
                group[row.id] = row
            for row_id, batch_item in batch_rows.items():
                row = _intra_message_input_group_row(
                    batch_item, order_seq=batch_item.orderSeq, stored=None
                )
                if row is None:  # unreachable: kind checked above
                    continue
                group[row_id] = row
                batch_ids.add(row_id)
            groups.append(group)
        corrected = await self._repack_intra_message_group(
            conn,
            session_id,
            groups,
            logger_context=(session_id, None),
            # Every slot the batch has already allocated (not written yet) is
            # off limits to an in-place correction, or a corrected row and an
            # unrelated in-batch row could end up sharing an order_seq.
            extra_occupied={item.orderSeq for item in items},
        )
        if corrected is None:
            return []
        # Rewrite the corrected in-batch rows on ``items`` in place so the
        # caller's upsert carries the new ``order_seq``; the corrected on-disk
        # siblings come back as extra rows for the caller to upsert.
        for index, item in enumerate(items):
            new_order_seq = corrected.get(item.id)
            if new_order_seq is not None and new_order_seq != item.orderSeq:
                items[index] = item.model_copy(update={"orderSeq": new_order_seq})
        movers = self._intra_message_movers(
            corrected, groups, skip_ids=batch_ids
        )
        if len(movers) < 2:
            return movers
        # The same duplicate-slot rule as the chain insert: publish the
        # corrected siblings so each move lands in a slot the previous one
        # vacated. Otherwise a client rendering each event draws the repaired
        # group split around a duplicate orderSeq for one frame per row.
        stored_order = [
            (row.id, row.order_seq)
            for group in groups
            for row in group.values()
        ]
        publication_order = chain_publication_order(
            stored_order=stored_order,
            planned_order=corrected,
            published_ids=[mover.id for mover in movers],
        )
        by_id = {mover.id: mover for mover in movers}
        ordered = [
            by_id[item_id]
            for item_id in publication_order
            if item_id in by_id
        ]
        ordered_ids = {mover.id for mover in ordered}
        ordered.extend(mover for mover in movers if mover.id not in ordered_ids)
        return ordered

    async def _apply_intra_message_order_to_snapshot(
        self,
        conn: AsyncConnection,
        session_id: str,
        items: list[TimelineItem],
    ) -> None:
        """Enforce the intra-message invariant across a complete snapshot.

        A snapshot replaces every row, so every sibling is in ``items`` and the
        repair needs no stored-row lookup: the snapshot's own slot set is the
        whole collision domain. Corrected ``order_seq`` values are written back
        onto ``items`` in place. A snapshot that already holds the invariant is
        untouched (strict corrector).
        """

        groups: list[dict[str, _IntraMessageGroupRow]] = []
        by_group: dict[str, dict[str, _IntraMessageGroupRow]] = {}
        slots: set[int] = set()
        for item in items:
            slots.add(item.orderSeq)
            row = _intra_message_input_group_row(
                item, order_seq=item.orderSeq, stored=None
            )
            group_key = _intra_message_input_group_key(item)
            if row is None or group_key is None:
                continue
            by_group.setdefault(group_key, {})[item.id] = row
        if not by_group:
            return
        groups.extend(by_group.values())
        corrected = await self._repack_intra_message_group(
            conn,
            session_id,
            groups,
            logger_context=(session_id, None),
            occupation=slots,
        )
        if corrected is None:
            return
        for index, item in enumerate(items):
            new_order_seq = corrected.get(item.id)
            if new_order_seq is not None and new_order_seq != item.orderSeq:
                items[index] = item.model_copy(update={"orderSeq": new_order_seq})

    async def _load_intra_message_group(
        self,
        conn: AsyncConnection,
        session_id: str,
        group_key: str,
    ) -> list[_IntraMessageGroupRow]:
        """The stored rows of one assistant-message group.

        The group key is the message id every kind of row resolves to
        (``timeline_message_group_key``): a body/reasoning row stores it as its
        own ``native_item_id``, a tool row as its ``native_message_id``. The
        query therefore gathers both — a row whose ``native_message_id`` is the
        key, or a row with no ``native_message_id`` whose ``native_item_id`` is
        the key — so a message's tool rows join its body/reasoning rows in one
        group. Every row is re-keyed in Python from its own two ids and dropped
        if that resolves elsewhere, so a surprising SQL match can never smuggle
        a foreign row into the group.
        """

        rows = (
            await conn.execute(
                select(
                    timeline_items_t.c.id,
                    timeline_items_t.c.type,
                    timeline_items_t.c.order_seq,
                    timeline_items_t.c.native_message_id,
                    timeline_items_t.c.native_item_id,
                    timeline_items_t.c.payload_json,
                ).where(
                    timeline_items_t.c.session_id == session_id,
                    or_(
                        timeline_items_t.c.native_message_id == group_key,
                        and_(
                            timeline_items_t.c.native_message_id.is_(None),
                            timeline_items_t.c.native_item_id == group_key,
                        ),
                    ),
                )
            )
        ).all()
        group: list[_IntraMessageGroupRow] = []
        for (
            row_id,
            row_type,
            row_order_seq,
            native_message_id,
            native_item_id,
            payload_json,
        ) in rows:
            if timeline_message_group_key(native_message_id, native_item_id) != group_key:
                continue
            kind, block_index = _stored_intra_message_row(row_type, payload_json)
            if kind is None:
                continue
            group.append(
                _IntraMessageGroupRow(
                    id=row_id,
                    kind=kind,
                    order_seq=int(row_order_seq),
                    stored=TimelineItem.model_validate_json(payload_json),
                    block_index=block_index,
                    content_block_index=_stored_intra_message_content_index(
                        payload_json
                    ),
                    content_block_index_source=_stored_content_block_index_source(
                        payload_json
                    ),
                )
            )
        return group

    async def _session_order_seq_occupation(
        self,
        conn: AsyncConnection,
        session_id: str,
    ) -> set[int]:
        """Every ``order_seq`` a row of this session already stores."""

        rows = (
            await conn.execute(
                select(timeline_items_t.c.order_seq).where(
                    timeline_items_t.c.session_id == session_id
                )
            )
        ).all()
        return {int(row[0]) for row in rows}

    @staticmethod
    def _free_slot_run(
        *,
        start: int,
        count: int,
        occupation: set[int],
        ceiling: int,
    ) -> list[int] | None:
        """``count`` consecutive unoccupied slots in ``[start, ceiling]``, or None.

        In-place means the group's rows stay inside the slot space the session
        already uses: a run that would need a slot above ``ceiling`` (the
        highest slot in play, including rows the caller has allocated but not
        yet written) defeats the point and returns ``None`` so the caller uses
        the fresh-block fallback instead. That bound is what keeps a search
        from walking off the end of a dense session and landing on a slot a
        concurrent in-batch row already holds.
        """

        if start < 1 or count < 1 or start > ceiling:
            return None
        run: list[int] = []
        slot = start
        while len(run) < count:
            if slot > ceiling:
                return None
            if slot in occupation:
                run.clear()
            else:
                run.append(slot)
            slot += 1
        return run or None

    async def _repack_intra_message_group(
        self,
        conn: AsyncConnection,
        session_id: str,
        groups: list[dict[str, _IntraMessageGroupRow]],
        *,
        logger_context: tuple[str, str | None],
        occupation: set[int] | None = None,
        extra_occupied: set[int] | None = None,
    ) -> dict[str, int] | None:
        """Corrected ``order_seq`` per row id for every broken group in ``groups``.

        Returns ``None`` when no group is broken (the strict-corrector fast
        path): nothing is written and **no session-wide query runs**, so a
        healthy write costs zero extra DB work (the red team measured the
        occupation scan at up to ~86 ms on the largest session — it must not
        fire when the invariant already holds).

        ``occupation`` is the set of slots already taken by rows the caller is
        not about to rewrite. It is read from the session by default; a
        complete-snapshot caller passes the snapshot's own slot set so the
        repair stays in-memory (the snapshot replaces every row, so the only
        collisions it must avoid are among its own items).

        A broken group is repacked **in place** whenever a run of free slots
        exists at the group's own position: the group keeps its place in the
        conversation and only its rows' relative order changes — reasoning
        rows first in their stored relative order, then the body, then the tool
        rows by declared block index. When no in-place run fits, the group falls
        back to a fresh contiguous block above ``base`` (the highest occupied
        slot); the running base advances past each block so two corrected groups
        can never share a slot.
        """

        corrected: dict[str, int] = {}
        repaired: list[tuple[int, int, int]] = []

        # Classify first; find the broken groups and their target-ordered row
        # lists. Nothing is written and no session-wide query runs when every
        # group is already correct — the 99.5% fast path must cost zero DB work.
        broken: list[list[_IntraMessageGroupRow]] = []
        for group in groups:
            target = _intra_message_target_rows(group)
            if target is None:
                continue  # not orderable, or already correct: strict, no write
            broken.append(target)
        if not broken:
            return None

        # Only a broken group needs the slot occupancy (for the in-place
        # preference). Deferred to here so the healthy path never pays for the
        # scan.
        if occupation is None:
            occupation = await self._session_order_seq_occupation(conn, session_id)
        else:
            occupation = set(occupation)

        # Slots that must never be handed out: every slot a row the caller is
        # NOT rewriting currently holds, every slot an in-batch row the caller
        # has ALREADY allocated but not yet written, plus every slot a rewritten
        # row is currently in (those become free only for the group that owns
        # them). ``claimed`` accumulates the NEW slots this call has assigned,
        # so a later broken group can never reuse a slot an earlier one just
        # took (the red-team cross-group collision: two independent messages
        # landing on the same ``order_seq``).
        own_slots = {row.order_seq for group in groups for row in group.values()}
        # A group may reclaim its OWN current slots (``own_slots``), including
        # the ones its in-batch rows were handed — those are in ``extra_occupied``
        # too, so they must be subtracted there as well. Leaving them in the
        # blocked set would make the in-place run unreachable for every in-batch
        # group and push each one to a fresh block at the end of the session,
        # which is exactly the "message teleports to the bottom" behaviour the
        # in-place preference exists to avoid.
        foreign_slots = (occupation - own_slots) | ((extra_occupied or set()) - own_slots)
        claimed: set[int] = set()
        # The highest slot in play. An in-place run must stay at or below it;
        # the fresh-block fallback lands above it. Both include the caller's
        # in-flight allocations so a corrected row can never collide with a
        # batch row that has a slot but is not written yet.
        ceiling = max(
            [max(occupation, default=0), *own_slots, *(extra_occupied or set())]
        )
        base = ceiling
        for ordered in broken:
            start = min(row.order_seq for row in ordered)
            # This group may reclaim its OWN current slots but nothing else:
            # not a foreign slot, not an in-flight batch slot, not a slot an
            # earlier group already claimed.
            blocked = foreign_slots | claimed | (
                own_slots - {row.order_seq for row in ordered}
            )
            slots = self._free_slot_run(
                start=start,
                count=len(ordered),
                occupation=blocked,
                ceiling=ceiling,
            )
            if slots is None:
                # No in-place run fits; fall back to a fresh block above base.
                base = max(base, max(blocked, default=0))
                slots = [base + offset for offset in range(1, len(ordered) + 1)]
                base = base + len(ordered)
            for row, new_order_seq in zip(ordered, slots, strict=True):
                if row.order_seq != new_order_seq:
                    corrected[row.id] = new_order_seq
                claimed.add(new_order_seq)
            repaired.append(
                (
                    sum(1 for row in ordered if row.kind == "reasoning"),
                    sum(1 for row in ordered if row.kind == "message"),
                    sum(1 for row in ordered if row.kind == "tool"),
                )
            )
        logger.debug(
            "Timeline intra-message order repaired session_id={} group_key={} groups={}",
            logger_context[0],
            logger_context[1],
            repaired,
        )
        return corrected

    @staticmethod
    def _intra_message_movers(
        corrected: dict[str, int],
        groups: list[dict[str, _IntraMessageGroupRow]],
        *,
        skip_ids: set[str],
    ) -> list[TimelineItem]:
        """Stored rows that must be rewritten to a corrected ``order_seq``.

        The incoming / in-batch rows are the caller's to write (it rebuilds
        them itself), so they are passed in ``skip_ids``; the on-disk siblings
        are returned as rows the caller upserts beside its own.
        """

        movers: list[TimelineItem] = []
        for group in groups:
            for row in group.values():
                if row.id in skip_ids or row.stored is None:
                    continue
                new_order_seq = corrected.get(row.id)
                if new_order_seq is None or new_order_seq == row.order_seq:
                    continue
                movers.append(row.stored.model_copy(update={"orderSeq": new_order_seq}))
        return movers

    @asynccontextmanager
    async def _timeline_lock(self, session_id: str) -> AsyncIterator[None]:
        """Serialize concurrent writers for one session timeline."""

        lock_key = session_timeline_lock_key(session_id)
        async with self._engine.connect() as conn:
            await conn.execute(text("SELECT pg_advisory_lock(:k)"), {"k": lock_key})
            try:
                yield
            finally:
                try:
                    await conn.execute(
                        text("SELECT pg_advisory_unlock(:k)"),
                        {"k": lock_key},
                    )
                except Exception:  # noqa: BLE001, S110
                    pass


# The age-probe bound sits this far past the real cutoff. It must exceed any
# real-world ISO-8601 spelling skew (timezone offsets go up to 14h, plus
# sub-second fraction spellings), so the SQL probe cannot miss a stale row
# whose offset spelling sorts after the cutoff string. Rows inside this band
# ride along and are dropped by the exact parsed comparison.
_STALE_PROBE_MARGIN_HOURS = 15


def _stale_probe_bound(older_than: datetime) -> str:
    """Lexical superset bound for stored ``item_time`` strings.

    ``item_time`` values are ISO-8601 strings; comparing them against a
    chronologically formatted cutoff would be wrong across the ``Z`` and
    ``+00:00`` spellings and across non-UTC offsets, so the SQL probe only
    narrows the candidate set and ``_timestamp_is_older_than`` proves the age.
    """

    bound = older_than + timedelta(hours=_STALE_PROBE_MARGIN_HOURS)
    return bound.astimezone(UTC).strftime("%Y-%m-%dT%H:%M:%S")


def _parse_utc_timestamp(value: str | None) -> datetime | None:
    """Parse one stored ISO-8601 timestamp; ``None`` when unparsable."""

    if not value:
        return None
    try:
        parsed = datetime.fromisoformat(value)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return parsed.replace(tzinfo=UTC)
    return parsed


def _timestamp_is_older_than(
    value: str | None,
    older_than: datetime,
    *,
    allow_missing: bool = False,
) -> bool:
    """True only when ``value`` parses and sits before ``older_than``.

    A missing value follows ``allow_missing`` (a session that never recorded
    activity is silent); an unparsable value is never treated as old — the
    janitor must never close a row whose age it cannot actually read.
    """

    if not value:
        return allow_missing
    parsed = _parse_utc_timestamp(value)
    if parsed is None:
        return False
    return parsed < older_than


async def update_source_observed_at(
    conn: AsyncConnection,
    *,
    session_id: str,
    source_observed_at: str | None,
) -> None:
    if source_observed_at is None:
        return
    await conn.execute(
        update(sessions_t)
        .where(sessions_t.c.id == session_id)
        .values(source_observed_at=source_observed_at)
    )


def session_timeline_lock_key(session_id: str) -> int:
    """Hash a session ID into a signed 64-bit PostgreSQL advisory lock key."""

    digest = hashlib.sha256(session_id.encode("utf-8")).digest()
    return int.from_bytes(digest[:8], "big", signed=True)


def _timeline_message_group_key_expr() -> Any:
    """SQL for ``timeline_message_group_key``: the message a row belongs to.

    ``coalesce(native_message_id, native_item_id)`` — a tool row resolves to
    its ``native_message_id`` and a body/reasoning row to its (non-NULL)
    ``native_item_id``. Centralised so the sweep's key expression is defined
    once and cannot drift from the Python helper the writer uses. Returns a
    nullable expression: a row with neither id yields NULL and drops out.
    """

    return func.coalesce(
        timeline_items_t.c.native_message_id,
        timeline_items_t.c.native_item_id,
    )


@dataclass(frozen=True, slots=True)
class _IntraMessageGroupRow:
    """One stored row of a message's intra-message order group.

    ``kind`` is ``"reasoning"``, ``"message"`` or ``"tool"`` (the kinds the
    message-group invariant speaks about). ``stored`` is the full row for a
    sibling already on disk, or ``None`` for the in-flight row whose stored
    payload/model is supplied by the caller — the caller only needs its id and
    kind. ``block_index`` is the tool block's index inside its message's
    ``content`` (``source.blockIndex``), the truth a tool row is ordered by; it
    is ``None`` for every non-tool row and for a tool row whose Runtime did not
    declare it (v2_43), in which case the whole group is left untouched (see
    ``_intra_message_target_rows``).
    """

    id: str
    kind: str
    order_seq: int
    stored: TimelineItem | None
    block_index: int | None = None
    content_block_index: int | None = None
    # ``source.contentBlockIndexSource``: ``"message"`` only when the Runtime
    # read the index from the message's assembled content array. Any other
    # value (``"legacy"``, None) means the index was derived, and the group
    # must not be ordered by it (pp 2026-11-20).
    content_block_index_source: str | None = None


# The Runtime protocol's ``SystemContentKind`` reasoning member. Named and
# centralised so the classification is auditable and a future Runtime that
# spells its reasoning block differently has one place to extend.
_REASONING_CONTENT_KINDS = frozenset({"reasoning"})


def _intra_message_kind(item_type: str, content: Any) -> str | None:
    """Classify one item as ``"reasoning"``, ``"message"``, ``"tool"`` or none.

    Generic on purpose: reasoning is ``type == "system"`` with a
    ``content.kind`` in ``_REASONING_CONTENT_KINDS``, a message body is
    ``type == "message"`` and a tool row is ``type == "tool"`` — the same
    free-JSON ``content.kind`` convention the agent-card readers use
    (``_agent_call_task_ids``). No provider or runtime is consulted, so a
    Runtime that never reports a native item id (no group) is untouched and a
    future Runtime is classified by shape alone.

    Provider boundary (verified in production): the Runtimes we ship — Claude
    and Codex — both store their reasoning as ``type == "system"`` with
    ``content.kind == "reasoning"``, so both are covered. A Runtime that stored
    reasoning under ``type == "message"`` would be treated as a *body* row
    (which is what the protocol says ``message`` means); that shape is not
    produced by our adapters and is out of scope by contract.
    """

    if item_type == "message":
        return "message"
    if item_type == "tool":
        # A tool row is orderable only by its declared ``source.blockIndex``;
        # whether that index is present is decided by the group (see
        # ``_intra_message_target_rows``), which leaves the whole group alone
        # when any tool row omits it.
        return "tool"
    if item_type == "system" and isinstance(content, Mapping) and content.get(
        "kind"
    ) in _REASONING_CONTENT_KINDS:
        return "reasoning"
    return None


def _intra_message_block_index(value: Any) -> int | None:
    """A declared tool block index, or ``None`` when it is not a plain int.

    ``bool`` is an ``int`` subclass but is never a real block index, so it is
    rejected like any other non-int. Every other shape (missing, a string, a
    float) yields ``None`` and the group it lives in is left untouched.
    """

    if isinstance(value, int) and not isinstance(value, bool):
        return value
    return None


def _stored_intra_message_row(
    row_type: str,
    payload_json: str,
) -> tuple[str | None, int | None]:
    """``(kind, block_index)`` for one stored row; ``(None, None)`` otherwise.

    Total by construction: a payload that cannot be read as a mapping — or a
    row of no orderable kind — yields ``(None, None)`` (an unreadable row is
    never ordered). The block index is read from ``source.blockIndex`` of the
    same payload, so a stored tool row and an in-flight one classify
    identically.
    """

    try:
        payload = json.loads(payload_json)
    except (TypeError, ValueError):
        return None, None
    if not isinstance(payload, dict):
        return None, None
    kind = _intra_message_kind(row_type, payload.get("content"))
    if kind is None:
        return None, None
    source = payload.get("source")
    block_index = (
        _intra_message_block_index(source.get("blockIndex"))
        if isinstance(source, dict)
        else None
    )
    return kind, block_index


def _preserve_content_block_index(existing: Any, item: Any) -> Any:
    """Keep a stored absolute content index when a rewrite omits or downgrades it.

    A live frame carries one content block and cannot declare the index; the
    history/turn-end projection can. Writes replace the payload, so without
    this carry a live rewrite after a history sync would erase the truth and
    the group would fall back to RBT for the rest of the session
    (pp 2026-11-19).

    The carry includes the declaration's source. A rewrite that only carries a
    derived (legacy) index must never replace a stored message-sourced truth —
    the derivation is the very input that inverted the order on the
    OpenAI-format channel (pp 2026-11-20). The upgrade direction stays open:
    a message-sourced write replaces a stored legacy one.
    """

    if existing is None or item is None:
        return item
    stored = existing.source.contentBlockIndex
    stored_source = existing.source.contentBlockIndexSource
    if item.source.contentBlockIndex is not None:
        if (
            item.source.contentBlockIndexSource != "message"
            and stored_source == "message"
            and stored is not None
        ):
            return item.model_copy(
                update={
                    "source": item.source.model_copy(
                        update={
                            "contentBlockIndex": stored,
                            "contentBlockIndexSource": stored_source,
                        }
                    )
                }
            )
        return item
    if stored is None:
        return item
    return item.model_copy(
        update={
            "source": item.source.model_copy(
                update={
                    "contentBlockIndex": stored,
                    "contentBlockIndexSource": stored_source,
                }
            )
        }
    )


def _stored_intra_message_content_index(payload_json: str) -> int | None:
    """The stored row's absolute content index (``source.contentBlockIndex``).

    Separate from ``blockIndex`` on purpose: the legacy tool field is a
    tool-only ordinal while this one indexes the whole message content. A
    payload that cannot be read as a mapping, or that declares no index,
    yields ``None`` — the group then keeps the legacy RBT order.
    """

    try:
        payload = json.loads(payload_json)
    except (TypeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    source = payload.get("source")
    if not isinstance(source, dict):
        return None
    return _intra_message_block_index(source.get("contentBlockIndex"))


def _stored_content_block_index_source(payload_json: str) -> str | None:
    """The stored row's ``source.contentBlockIndexSource``, if it is one we know.

    ``"message"`` is the only value the repair trusts; anything else (an
    unknown string, a missing field from an older payload) is reported as
    None — the group then falls back to RBT, never to a derived index.
    """

    try:
        payload = json.loads(payload_json)
    except (TypeError, ValueError):
        return None
    if not isinstance(payload, dict):
        return None
    source = payload.get("source")
    if not isinstance(source, dict):
        return None
    value = source.get("contentBlockIndexSource")
    return value if value in {"message", "legacy"} else None


def _intra_message_input_group_key(item: TimelineItem | TimelineItemIn) -> str | None:
    """The assistant-message key an in-flight row belongs to.

    ``source.nativeMessageId`` for a tool row (its own ``itemId`` is the call
    id), ``source.itemId`` for a body/reasoning row — the same resolution the
    stored rows use via ``_row_values``'s two columns. ``None`` when neither id
    is present, in which case the row cannot join a group and is left alone.
    """

    return timeline_message_group_key(
        item.source.nativeMessageId, item.source.itemId
    )


def _intra_message_input_group_row(
    item: TimelineItem | TimelineItemIn,
    *,
    order_seq: int,
    stored: TimelineItem | None,
) -> _IntraMessageGroupRow | None:
    """Classify one in-flight row for its group; ``None`` for no orderable kind.

    Mirrors ``_stored_intra_message_row`` so a row is classified identically
    whether it arrives in flight or is read back from disk: the block index
    comes from ``source.blockIndex`` and is present only on a tool row that
    declares one.
    """

    kind = _intra_message_kind(item.type, item.content)
    if kind is None:
        return None
    return _IntraMessageGroupRow(
        id=item.id,
        kind=kind,
        order_seq=order_seq,
        stored=stored,
        block_index=(
            _intra_message_block_index(item.source.blockIndex)
            if kind == "tool"
            else None
        ),
        content_block_index=_intra_message_block_index(
            item.source.contentBlockIndex
        ),
        content_block_index_source=(
            item.source.contentBlockIndexSource
            if item.source.contentBlockIndexSource in {"message", "legacy"}
            else None
        ),
    )


def _live_item_may_join_group(item: TimelineItem | TimelineItemIn) -> bool:
    """Whether the placement pass should look for a stored message group.

    Tool and reasoning rows always belong to the assistant message that
    produced them. A body row normally starts a new message and appends; it is
    only a placement candidate when its group already has stored rows (a late
    body), which the helper decides from the loaded group. Subagent child body
    rows are excluded: they render inside their card, not the main timeline.
    Child tool/reasoning rows stay candidates, but ``_plan_live_sibling_order``
    only places them into a free slot (see ``_is_subagent_child``).
    """

    kind = _intra_message_kind(item.type, item.content)
    if kind in {"tool", "reasoning"}:
        return True
    if kind != "message" or item.role != "assistant":
        return False
    return not _is_subagent_child(item)


def _is_subagent_child(item: TimelineItem | TimelineItemIn) -> bool:
    """A sub-agent child row (``content.parentItemId``).

    The live placement never renumbers stored rows for one (pp 2026-12-04,
    sess_WkjBN-8hrFjxvQ 20:14–20:16 UTC: 67 placements in 3 minutes while
    sub-agents ran in parallel, up to 12 movers each, each mover a client
    ``timeline.row.moved`` and a regroup). A child takes a free integer inside
    its message when one exists, else it appends: the card orders its own
    children, and its rows never sit between main-timeline rows anyway.
    """

    content = item.content
    return isinstance(content, Mapping) and bool(content.get("parentItemId"))


#: How many stored rows the live placement reads above the insertion floor.
#: The plan needs the interval between the anchors and the smallest block above
#: it; this slice covers every production case seen so far, and the rare miss
#: falls back to the complete order map.
_PLACEMENT_SCAN_LIMIT = 512

#: A live placement that has to renumber more stored rows than this logs at
#: warning level. 200 is above every production sample seen so far (3–35 rows
#: on 2026-11-10); crossing it is the signal to reopen the fractional-index
#: decision, not a threshold the code itself acts on.
_PLACEMENT_MOVER_WARN = 200


def _block_reaches_window_end(orders: Iterable[int], after: int) -> bool:
    """Whether the contiguous run above ``after`` reaches the slice's end.

    True means the bounded slice cannot prove the next free integer is free:
    stored rows beyond the slice may continue the same run. The caller must
    read the complete map instead of letting the plan pick a slot that may
    already be taken.
    """

    values = {value for value in orders if value > after}
    if not values:
        return False
    highest = max(values)
    value = after + 1
    while value in values:
        value += 1
    return value > highest


def _intra_message_target_order(
    group: Mapping[str, _IntraMessageGroupRow],
) -> list[_IntraMessageGroupRow] | None:
    """``group``'s rows in target order, or ``None`` when order is unknown.

    The target order of one assistant message is ``RBT``:

    - **reasoning** rows first, keeping their stored ``(order_seq, id)`` order;
    - then the **body** (``message``) rows, likewise;
    - then the **tool** rows by declared ``blockIndex`` ascending (ties broken
      by the same stable ``(order_seq, id)`` key).

    ``None`` means the group cannot be ordered from truth: fewer than two
    orderable rows, or a tool row without a declared ``blockIndex`` (the
    "guess nothing" rule — ``order_seq`` is the very value under repair).
    Unlike the strict corrector wrapper below this ignores whether the current
    order already matches, so a late sibling can be given its proper place.
    """

    rows = list(group.values())
    if len(rows) < 2:
        return None  # singleton group: no invariant to enforce
    # Truth first: when every orderable row of the message declares its
    # absolute content index *and the message itself is the source of it*,
    # keep the message's real block order. RBT below is the repair for rows
    # that arrived without that truth; it must not rewrite a group that has
    # it. A message may legitimately emit a tool call before its trailing
    # text, and moving that tool below the text split the client's step group
    # into a lone tool row (pp 2026-11-19).
    #
    # A derived index is not truth. Older connectors counted transcript lines
    # (block *completion* order) and declared the result as the absolute
    # index; on the OpenAI-format model channel that inverted every text+tool
    # message and the repair then moved the tool rows above the body
    # (pp 2026-11-20). Only ``contentBlockIndexSource == "message"`` may drive
    # a reorder; anything else falls through to RBT. Indexes that collide are
    # treated the same way: a message cannot place two blocks at one index, so
    # the declaration is broken and the group is ordered by RBT instead.
    if all(
        row.content_block_index is not None
        and row.content_block_index_source == "message"
        for row in rows
    ):
        indexes = [row.content_block_index for row in rows]
        if len(set(indexes)) == len(indexes):
            return sorted(
                rows,
                key=lambda row: (row.content_block_index, row.order_seq, row.id),
            )
    reasoning = sorted(
        (row for row in group.values() if row.kind == "reasoning"),
        key=lambda row: (row.order_seq, row.id),
    )
    messages = sorted(
        (row for row in group.values() if row.kind == "message"),
        key=lambda row: (row.order_seq, row.id),
    )
    tools = [row for row in group.values() if row.kind == "tool"]
    # A tool row without a declared block index makes the whole group's target
    # order unknown; "宁缺勿假": leave it alone rather than order by arrival.
    if tools and any(row.block_index is None for row in tools):
        return None
    tools.sort(key=lambda row: (row.block_index, row.order_seq, row.id))
    if len(reasoning) + len(messages) + len(tools) < 2:
        return None  # singleton group: no invariant to enforce
    return [*reasoning, *messages, *tools]


def _intra_message_target_rows(
    group: Mapping[str, _IntraMessageGroupRow],
) -> list[_IntraMessageGroupRow] | None:
    """``group``'s target order when the stored order is broken, else ``None``.

    The strict-corrector contract: ``None`` means "leave this group
    byte-identical, write nothing". Only a group whose current ``order_seq``
    order actually differs from ``_intra_message_target_order`` returns a list
    — the sole case that triggers the (query-costing) repack.
    """

    target = _intra_message_target_order(group)
    if target is None:
        return None
    current = sorted(group.values(), key=lambda row: (row.order_seq, row.id))
    if [row.id for row in current] == [row.id for row in target]:
        return None  # already in target order: strict corrector, no write
    return target


def _agent_call_task_ids(content: Any) -> set[str]:
    """The task ids an agent-call content names; empty for every other item."""

    if not isinstance(content, Mapping) or content.get("kind") != "agent_call":
        return set()
    agents = content.get("agents")
    if not isinstance(agents, Mapping):
        return set()
    return {key for key in agents if isinstance(key, str) and key}


def _stored_agent_call_task_ids(payload_json: str) -> set[str]:
    """The task ids a stored timeline row names; empty for non-agent rows.

    Total by construction: a row whose payload cannot be read as an
    agent-call content yields the empty set, and the empty set never prunes.
    """

    try:
        payload = json.loads(payload_json)
    except (TypeError, ValueError):
        return set()
    if not isinstance(payload, dict):
        return set()
    return _agent_call_task_ids(payload.get("content"))
