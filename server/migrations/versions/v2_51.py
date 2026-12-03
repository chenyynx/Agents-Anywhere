"""Index the main-timeline turn boundaries for turn-aligned history pages.

The opt-in ``pageBy=turn`` timeline reader cuts a page only at the start of a
turn: it needs "the N-th turn boundary before ``order_seq``" for one session.
A boundary is a main row (``parent_item_id IS NULL``) that is either a hidden
``turn.start`` / ``turn.end`` marker or a user message. Without an index that
lookup walks every main row of a long session (the only covering index,
``idx_timeline_items_session_parent_order``, has no ``type``/``role``), so this
migration adds a *partial* index holding only those rows — a few per turn —
keyed ``(session_id, type, order_seq)``. The reader repeats the predicate as
literal SQL so PostgreSQL can prove it matches.

Nothing is backfilled: an index is derived state. The build runs
``CONCURRENTLY`` inside its own ``autocommit_block`` (same pattern as v2_47),
so a large ``timeline_items`` is never write-locked, and a previous failed
build's INVALID shell is dropped and rebuilt. An old server ignores the index.

Revision ID: v2_51
Revises: v2_50
"""

from __future__ import annotations

from collections.abc import Sequence

import sqlalchemy as sa
from alembic import op

revision: str = "v2_51"
down_revision: str | None = "v2_50"
branch_labels: str | Sequence[str] | None = None
depends_on: str | Sequence[str] | None = None

TURN_BOUNDARY_INDEX = "idx_timeline_items_session_turn_boundary"
# Kept verbatim in step with ``schema.TURN_BOUNDARY_INDEX_PREDICATE``; a
# migration must not import application code that can change after release.
_TURN_BOUNDARY_PREDICATE = (
    "parent_item_id IS NULL AND (type IN ('turn.start', 'turn.end') "
    "OR (type = 'message' AND role = 'user'))"
)
_LOCK_TIMEOUT = "5s"


def _bound_lock_wait() -> None:
    """Cap how long the CONCURRENTLY build waits for its lock (see v2_47)."""

    if op.get_bind().dialect.name != "postgresql":
        return
    op.execute(sa.text(f"SET lock_timeout = '{_LOCK_TIMEOUT}'"))


def _index_exists(name: str) -> bool:
    bind = op.get_bind()
    if bind.dialect.name == "sqlite":
        statement = sa.text(
            "SELECT 1 FROM sqlite_master WHERE type = 'index' AND name = :name"
        )
    else:
        statement = sa.text("SELECT 1 FROM pg_indexes WHERE indexname = :name")
    return bind.execute(statement, {"name": name}).first() is not None


def _index_is_usable(name: str) -> bool:
    """Whether a planner-usable (``indisvalid``) index of this name exists."""

    bind = op.get_bind()
    if bind.dialect.name == "sqlite":
        return _index_exists(name)
    row = bind.execute(
        sa.text(
            "SELECT i.indisvalid FROM pg_class c "
            "JOIN pg_index i ON i.indexrelid = c.oid "
            "WHERE c.relname = :name AND c.relkind = 'i'"
        ),
        {"name": name},
    ).first()
    return bool(row and row[0])


def _drop_index_concurrently(name: str) -> None:
    bind = op.get_bind()
    op.drop_index(
        name,
        table_name="timeline_items",
        if_exists=True,
        **(
            {"postgresql_concurrently": True}
            if bind.dialect.name == "postgresql"
            else {}
        ),
    )


def upgrade() -> None:
    with op.get_context().autocommit_block():
        if _index_is_usable(TURN_BOUNDARY_INDEX):
            return
        _bound_lock_wait()
        if _index_exists(TURN_BOUNDARY_INDEX):
            _drop_index_concurrently(TURN_BOUNDARY_INDEX)
        op.create_index(
            TURN_BOUNDARY_INDEX,
            "timeline_items",
            ["session_id", "type", "order_seq"],
            unique=False,
            postgresql_concurrently=True,
            postgresql_where=sa.text(_TURN_BOUNDARY_PREDICATE),
            sqlite_where=sa.text(_TURN_BOUNDARY_PREDICATE),
        )


def downgrade() -> None:
    if _index_exists(TURN_BOUNDARY_INDEX):
        with op.get_context().autocommit_block():
            _bound_lock_wait()
            _drop_index_concurrently(TURN_BOUNDARY_INDEX)
